import Accelerate
import AppKit
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

struct DiveError: LocalizedError, Equatable {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
struct ModelFormatError:LocalizedError {
    let description:String
    let details:[String:String]
    init(description:String,details:[String:String]=[:]) {
        self.description=description
        self.details=details
    }
    var errorDescription:String? {description}
}
enum TargetMoved:LocalizedError {
    case beforeDispatch
    case hitChanged(String)
    var diagnostic:String {
        if case .hitChanged(let details)=self {return details}
        return "target"
    }
    var errorDescription:String? {"控件已改变，本次没有派发点击。"}
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Layer A firewall: zero-false-positive structured secret redaction ONLY.
    /// Never matches 13-19 digit order IDs/timestamps, UUIDs/Git SHAs, `ep-`/`pk-`, or natural-language phrases.
    var redacted: String {
        let scalars = Array(self.unicodeScalars)
        let n = scalars.count
        var out = ""
        out.reserveCapacity(self.utf8.count)
        var i = 0

        func isASCIIAlnum(_ u: UnicodeScalar) -> Bool {
            (u.value >= 97 && u.value <= 122) || (u.value >= 65 && u.value <= 90)
                || (u.value >= 48 && u.value <= 57)
        }
        func isIdentChar(_ u: UnicodeScalar) -> Bool {
            isASCIIAlnum(u) || u == "_" || u == "-"
        }
        func isGitHubTokenChar(_ u: UnicodeScalar) -> Bool {
            isASCIIAlnum(u) || u == "_"
        }
        func isSlackTokenChar(_ u: UnicodeScalar) -> Bool {
            isASCIIAlnum(u) || u == "-"
        }
        func isTokenBodyChar(_ u: UnicodeScalar) -> Bool {
            isIdentChar(u) || u == "."
        }
        func isSpaceOrTab(_ u: UnicodeScalar) -> Bool {
            u == " " || u == "\t"
        }
        func isValueStop(_ u: UnicodeScalar) -> Bool {
            u == "\"" || u == "'" || u == "," || u == "}" || u == "&"
                || CharacterSet.whitespacesAndNewlines.contains(u)
        }
        func isWordBoundaryBefore(_ idx: Int) -> Bool {
            idx == 0 || !isIdentChar(scalars[idx - 1])
        }
        func matchASCIICaseInsensitive(_ idx: Int, _ target: [UnicodeScalar]) -> Bool {
            guard idx + target.count <= n else { return false }
            for k in 0..<target.count {
                let a = scalars[idx + k].value
                let b = target[k].value
                let la = (a >= 65 && a <= 90) ? a + 32 : a
                if la != b { return false }
            }
            return true
        }
        func matchExact(_ idx: Int, _ target: [UnicodeScalar]) -> Bool {
            guard idx + target.count <= n else { return false }
            for k in 0..<target.count {
                if scalars[idx + k] != target[k] { return false }
            }
            return true
        }

        let skPrefix: [UnicodeScalar] = ["s", "k", "-"]
        let arkPrefix: [UnicodeScalar] = ["a", "r", "k", "-"]
        let eyJPrefix: [UnicodeScalar] = ["e", "y", "J"]
        let githubPatPrefix: [UnicodeScalar] = Array("github_pat_".unicodeScalars)
        let bearerPrefix: [UnicodeScalar] = ["b", "e", "a", "r", "e", "r"]
        let keyWords: [[UnicodeScalar]] = [
            Array("access_token".unicodeScalars),
            Array("refresh_token".unicodeScalars),
            Array("id_token".unicodeScalars),
            Array("client_secret".unicodeScalars),
            Array("api_key".unicodeScalars),
            Array("api-key".unicodeScalars),
            Array("api key".unicodeScalars),
            Array("apikey".unicodeScalars),
            Array("password".unicodeScalars),
            Array("token".unicodeScalars),
            Array("密码".unicodeScalars),
            Array("验证码".unicodeScalars),
        ]

        while i < n {
            // 1. sk-... / ark-... (>= 8 chars after prefix)
            if isWordBoundaryBefore(i) && (matchASCIICaseInsensitive(i, skPrefix) || matchASCIICaseInsensitive(i, arkPrefix)) {
                let prefixLen = matchASCIICaseInsensitive(i, skPrefix) ? 3 : 4
                var j = i + prefixLen
                while j < n && isTokenBodyChar(scalars[j]) { j += 1 }
                if j - (i + prefixLen) >= 8 {
                    out += "［已隐藏］"
                    i = j
                    continue
                }
            }

            // 1b. Multi-segment bare JWT: word boundary + case-sensitive eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}(?:\.[A-Za-z0-9_-]*)?
            if isWordBoundaryBefore(i) && matchExact(i, eyJPrefix) {
                var j = i + 3
                let seg1Start = j
                while j < n && isIdentChar(scalars[j]) { j += 1 }
                if j - seg1Start >= 10, j < n, scalars[j] == "." {
                    j += 1
                    let seg2Start = j
                    while j < n && isIdentChar(scalars[j]) { j += 1 }
                    if j - seg2Start >= 10 {
                        if j < n && scalars[j] == "." {
                            j += 1
                            while j < n && isIdentChar(scalars[j]) { j += 1 }
                        }
                        out += "［已隐藏］"
                        i = j
                        continue
                    }
                }
            }

            // 1c. GitHub prefixed tokens: gh[pousr]_[A-Za-z0-9_]{16,} and github_pat_[A-Za-z0-9_]{16,} (case-sensitive)
            if isWordBoundaryBefore(i) {
                var ghPrefixLen: Int?
                if i + 4 <= n && scalars[i] == "g" && scalars[i + 1] == "h" && scalars[i + 3] == "_" {
                    let c = scalars[i + 2]
                    if c == "p" || c == "o" || c == "u" || c == "s" || c == "r" {
                        ghPrefixLen = 4
                    }
                } else if matchExact(i, githubPatPrefix) {
                    ghPrefixLen = githubPatPrefix.count
                }
                if let pLen = ghPrefixLen {
                    var j = i + pLen
                    while j < n && isGitHubTokenChar(scalars[j]) { j += 1 }
                    if j - (i + pLen) >= 16 {
                        out += "［已隐藏］"
                        i = j
                        continue
                    }
                }
            }

            // 1d. Slack prefixed tokens: xox[abprs]-[A-Za-z0-9\-]{10,} (case-sensitive)
            if isWordBoundaryBefore(i) && i + 5 <= n
                && scalars[i] == "x" && scalars[i + 1] == "o" && scalars[i + 2] == "x" && scalars[i + 4] == "-" {
                let c = scalars[i + 3]
                if c == "a" || c == "b" || c == "p" || c == "r" || c == "s" {
                    var j = i + 5
                    while j < n && isSlackTokenChar(scalars[j]) { j += 1 }
                    if j - (i + 5) >= 10 {
                        out += "［已隐藏］"
                        i = j
                        continue
                    }
                }
            }

            // 2. bearer <non-whitespace>
            if isWordBoundaryBefore(i) && matchASCIICaseInsensitive(i, bearerPrefix) {
                var j = i + bearerPrefix.count
                if j < n && CharacterSet.whitespacesAndNewlines.contains(scalars[j]) {
                    while j < n && CharacterSet.whitespacesAndNewlines.contains(scalars[j]) { j += 1 }
                    let valStart = j
                    while j < n && !isValueStop(scalars[j]) { j += 1 }
                    if j > valStart {
                        out += "［已隐藏］"
                        i = j
                        continue
                    }
                }
            }

            // 3. (access_token|refresh_token|id_token|client_secret|api_key|password|token|密码|验证码)["|']? [:|=|：] <value>
            var matchedKeyLen: Int?
            if isWordBoundaryBefore(i) {
                for kw in keyWords {
                    let isASCII = kw.first.map { $0.value < 128 } ?? true
                    let ok = isASCII ? matchASCIICaseInsensitive(i, kw) : matchExact(i, kw)
                    if ok {
                        matchedKeyLen = kw.count
                        break
                    }
                }
            }
            if let klen = matchedKeyLen {
                var j = i + klen
                var keyClosedQuote: UnicodeScalar?
                if j < n && (scalars[j] == "\"" || scalars[j] == "'") {
                    keyClosedQuote = scalars[j]
                    j += 1
                }
                while j < n && isSpaceOrTab(scalars[j]) { j += 1 }
                if j < n && (scalars[j] == ":" || scalars[j] == "=" || scalars[j] == "：") {
                    j += 1
                    while j < n && isSpaceOrTab(scalars[j]) { j += 1 }
                    var valQuote: UnicodeScalar?
                    if j < n && (scalars[j] == "\"" || scalars[j] == "'") {
                        valQuote = scalars[j]
                        j += 1
                    }
                    let valStart = j
                    if let valQuote {
                        var escaped = false
                        while j < n {
                            let ch = scalars[j]
                            if ch == "\n" || ch == "\r" { break }
                            if escaped {
                                escaped = false
                            } else if ch == "\\" {
                                escaped = true
                            } else if ch == valQuote {
                                break
                            }
                            j += 1
                        }
                    } else {
                        while j < n && !isValueStop(scalars[j]) { j += 1 }
                    }
                    if j > valStart {
                        if let valQuote, j < n, scalars[j] == valQuote, keyClosedQuote == nil {
                            j += 1
                        }
                        out += "［已隐藏］"
                        i = j
                        continue
                    }
                }
            }

            out.unicodeScalars.append(scalars[i])
            i += 1
        }
        return out
    }

    private static func scanStructuredSecret(bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = bytes.count
        guard n >= 2 else { return false }

        @inline(__always)
        func lowerASCII(_ b: UInt8) -> UInt8 {
            (b >= 65 && b <= 90) ? (b &+ 32) : b
        }
        @inline(__always)
        func isASCIIAlnum(_ b: UInt8) -> Bool {
            (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57)
        }
        @inline(__always)
        func isIdent(_ b: UInt8) -> Bool {
            isASCIIAlnum(b) || b == 95 || b == 45
        }
        @inline(__always)
        func isGitHubChar(_ b: UInt8) -> Bool {
            isASCIIAlnum(b) || b == 95
        }
        @inline(__always)
        func isSlackChar(_ b: UInt8) -> Bool {
            isASCIIAlnum(b) || b == 45
        }
        @inline(__always)
        func isTokenBody(_ b: UInt8) -> Bool {
            isIdent(b) || b == 46
        }
        @inline(__always)
        func isASCIIWhitespace(_ b: UInt8) -> Bool {
            b == 32 || b == 9 || b == 10 || b == 13
        }
        @inline(__always)
        func isValueStop(_ b: UInt8) -> Bool {
            b == 34 || b == 39 || b == 92 || b == 44 || b == 125 || b == 38 || isASCIIWhitespace(b)
        }
        @inline(__always)
        func isBoundaryBefore(_ idx: Int) -> Bool {
            idx == 0 || !isIdent(bytes[idx - 1])
        }
        @inline(__always)
        func matchCI(_ idx: Int, _ target: StaticString) -> Bool {
            target.withUTF8Buffer { t in
                guard idx + t.count <= n else { return false }
                for k in 0..<t.count {
                    if lowerASCII(bytes[idx + k]) != t[k] { return false }
                }
                return true
            }
        }
        @inline(__always)
        func matchExact(_ idx: Int, _ target: StaticString) -> Bool {
            target.withUTF8Buffer { t in
                guard idx + t.count <= n else { return false }
                for k in 0..<t.count {
                    if bytes[idx + k] != t[k] { return false }
                }
                return true
            }
        }

        @inline(__always)
        func matchesRule3CredentialKeyword(at idx: Int, _ kw: StaticString) -> Bool {
            guard isBoundaryBefore(idx) else { return false }
            let klen = kw.utf8CodeUnitCount
            let isASCII = kw.withUTF8Buffer { ($0.first ?? 0) < 128 }
            let matched = isASCII ? matchCI(idx, kw) : matchExact(idx, kw)
            guard matched else { return false }
            var j = idx + klen
            if j < n && (bytes[j] == 34 || bytes[j] == 39) { j += 1 }
            while j < n && (bytes[j] == 32 || bytes[j] == 9) { j += 1 }
            guard j < n else { return false }
            return bytes[j] == 58 || bytes[j] == 61 || matchExact(j, "：")
        }

        for i in 0..<n {
            let b = bytes[i]
            let lb = lowerASCII(b)
            switch lb {
            case 0xC2: // UTF-8 U+00AD (C2 AD)
                if i + 1 < n && bytes[i + 1] == 0xAD { return true }
            case 0xE2: // UTF-8 U+200B..200F (E2 80 8B..8F), U+202A..202E (E2 80 AA..AE), U+2060..206F (E2 81 A0..AF)
                if i + 2 < n {
                    let b1 = bytes[i + 1]
                    let b2 = bytes[i + 2]
                    if b1 == 0x80 && ((b2 >= 0x8B && b2 <= 0x8F) || (b2 >= 0xAA && b2 <= 0xAE)) { return true }
                    if b1 == 0x81 && b2 >= 0xA0 && b2 <= 0xAF { return true }
                }
            case 0xEF: // UTF-8 U+FEFF BOM (EF BB BF)
                if i + 2 < n && bytes[i + 1] == 0xBB && bytes[i + 2] == 0xBF { return true }
            case 92: // '\' -> JSON default-ignorable escapes \u200X / \u202X / \u206X / \ufeff / \u00ad
                if i + 5 < n && lowerASCII(bytes[i + 1]) == 117 {
                    if matchCI(i, "\\u200") || matchCI(i, "\\u202") || matchCI(i, "\\u206")
                        || matchCI(i, "\\ufeff") || matchCI(i, "\\u00ad") {
                        return true
                    }
                }
            case 115: // 's' -> sk-, sk-ws-, sk-proj-
                if matchCI(i, "sk-ws-") || matchCI(i, "sk-proj-") { return true }
                if isBoundaryBefore(i) && matchCI(i, "sk-") {
                    var j = i + 3
                    while j < n && isTokenBody(bytes[j]) { j += 1 }
                    if j - (i + 3) >= 8 { return true }
                }
            case 97: // 'a' -> ark- (word-bounded), api_key=, access_token=, AIza, AKIA, Rule-3 api* keywords
                if (isBoundaryBefore(i) && matchCI(i, "ark-"))
                    || matchCI(i, "api_key=") || matchCI(i, "access_token=") {
                    return true
                }
                if matchesRule3CredentialKeyword(at: i, "access_token")
                    || matchesRule3CredentialKeyword(at: i, "api_key")
                    || matchesRule3CredentialKeyword(at: i, "api-key")
                    || matchesRule3CredentialKeyword(at: i, "api key")
                    || matchesRule3CredentialKeyword(at: i, "apikey") {
                    return true
                }
                if isBoundaryBefore(i) {
                    if matchExact(i, "AIza") {
                        var j = i + 4
                        while j < n && isIdent(bytes[j]) { j += 1 }
                        if j - (i + 4) >= 8 { return true }
                    } else if matchExact(i, "AKIA") {
                        var j = i + 4
                        while j < n && isASCIIAlnum(bytes[j]) { j += 1 }
                        if j - (i + 4) >= 8 { return true }
                    }
                }
            case 45: // '-' -> -----begin [optional ... ]private key (within 24 bytes after -----begin )
                if matchCI(i, "-----begin ") {
                    let searchEnd = Swift.min(n - 11, i + 11 + 24)
                    if i + 11 <= searchEnd {
                        for k in (i + 11)...searchEnd {
                            let c = bytes[k]
                            if c == 10 || c == 13 || c == 34 || c == 39 || c == 92 { break }
                            if matchCI(k, "private key") { return true }
                        }
                    }
                }
            case 103: // 'g' -> ghp_, gh[pousr]_, github_pat_
                if matchCI(i, "ghp_") { return true }
                if isBoundaryBefore(i) {
                    var pLen = 0
                    if i + 4 <= n && b == 103 && bytes[i + 1] == 104 && bytes[i + 3] == 95 {
                        let c = bytes[i + 2]
                        if c == 112 || c == 111 || c == 117 || c == 115 || c == 114 { pLen = 4 }
                    } else if matchExact(i, "github_pat_") {
                        pLen = 11
                    }
                    if pLen > 0 {
                        var j = i + pLen
                        while j < n && isGitHubChar(bytes[j]) { j += 1 }
                        if j - (i + pLen) >= 16 { return true }
                    }
                }
            case 112: // 'p' -> password
                if matchesRule3CredentialKeyword(at: i, "password") { return true }
            case 116: // 't' -> token
                if matchesRule3CredentialKeyword(at: i, "token") { return true }
            case 114: // 'r' -> refresh_token=, Rule-3 refresh_token
                if matchCI(i, "refresh_token=") || matchesRule3CredentialKeyword(at: i, "refresh_token") { return true }
            case 105: // 'i' -> id_token=, Rule-3 id_token
                if matchCI(i, "id_token=") || matchesRule3CredentialKeyword(at: i, "id_token") { return true }
            case 99: // 'c' -> client_secret=, Rule-3 client_secret
                if matchCI(i, "client_secret=") || matchesRule3CredentialKeyword(at: i, "client_secret") { return true }
            case 0xE5: // '密' -> 密码
                if matchesRule3CredentialKeyword(at: i, "密码") { return true }
            case 0xE9: // '验' -> 验证码
                if matchesRule3CredentialKeyword(at: i, "验证码") { return true }
            case 101: // 'e' -> eyJ... JWT
                if isBoundaryBefore(i) && matchExact(i, "eyJ") {
                    var j = i + 3
                    let seg1Start = j
                    while j < n && isIdent(bytes[j]) { j += 1 }
                    if j - seg1Start >= 10, j < n, bytes[j] == 46 {
                        j += 1
                        let seg2Start = j
                        while j < n && isIdent(bytes[j]) { j += 1 }
                        if j - seg2Start >= 10 { return true }
                    }
                }
            case 120: // 'x' -> xox[abprs]-
                if isBoundaryBefore(i) && i + 5 <= n
                    && b == 120 && bytes[i + 1] == 111 && bytes[i + 2] == 120 && bytes[i + 4] == 45 {
                    let c = bytes[i + 3]
                    if c == 97 || c == 98 || c == 112 || c == 114 || c == 115 {
                        var j = i + 5
                        while j < n && isSlackChar(bytes[j]) { j += 1 }
                        if j - (i + 5) >= 10 { return true }
                    }
                }
            case 98: // 'b' -> bearer + ANY ASCII whitespace (' ', '\t', '\n', '\r')
                if matchCI(i, "bearer") && i + 6 < n && isASCIIWhitespace(bytes[i + 6]) {
                    return true
                }
            default:
                break
            }
        }
        return false
    }

    /// Zero-allocation-friendly check for structured secret tokens, default-ignorable evasion,
    /// Rule-3 credential keys, and `Core/src/lib.rs:442-457` markers.
    var containsStructuredSecret: Bool {
        guard utf8.count >= 2 else { return false }
        if let found = utf8.withContiguousStorageIfAvailable({ Self.scanStructuredSecret(bytes: $0) }) {
            return found
        }
        let bytes = Array(utf8)
        return bytes.withUnsafeBufferPointer { Self.scanStructuredSecret(bytes: $0) }
    }

    /// Quote-safe structured secret scrubber: applies Rules 1/1b/1c/1d/1e/2 plus literal
    /// `Core/src/lib.rs:442-457` markers without Rule 3 consuming surrounding JSON quotes.
    var redactedStructuredSecrets: String {
        guard !isEmpty else { return self }
        let scalars = Array(self.unicodeScalars)
        let n = scalars.count
        var out = ""
        out.reserveCapacity(self.utf8.count)
        var i = 0

        func isASCIIAlnum(_ u: UnicodeScalar) -> Bool {
            (u.value >= 97 && u.value <= 122) || (u.value >= 65 && u.value <= 90)
                || (u.value >= 48 && u.value <= 57)
        }
        func isIdentChar(_ u: UnicodeScalar) -> Bool {
            isASCIIAlnum(u) || u == "_" || u == "-"
        }
        func isGitHubTokenChar(_ u: UnicodeScalar) -> Bool {
            isASCIIAlnum(u) || u == "_"
        }
        func isSlackTokenChar(_ u: UnicodeScalar) -> Bool {
            isASCIIAlnum(u) || u == "-"
        }
        func isTokenBodyChar(_ u: UnicodeScalar) -> Bool {
            isIdentChar(u) || u == "."
        }
        func isValueStop(_ u: UnicodeScalar) -> Bool {
            u == "\"" || u == "'" || u == "\\" || u == "," || u == "}" || u == "&"
                || CharacterSet.whitespacesAndNewlines.contains(u)
        }
        func isWordBoundaryBefore(_ idx: Int) -> Bool {
            idx == 0 || !isIdentChar(scalars[idx - 1])
        }
        func matchASCIICaseInsensitive(_ idx: Int, _ target: [UnicodeScalar]) -> Bool {
            guard idx + target.count <= n else { return false }
            for k in 0..<target.count {
                let a = scalars[idx + k].value
                let b = target[k].value
                let la = (a >= 65 && a <= 90) ? a + 32 : a
                if la != b { return false }
            }
            return true
        }
        func matchExact(_ idx: Int, _ target: [UnicodeScalar]) -> Bool {
            guard idx + target.count <= n else { return false }
            for k in 0..<target.count {
                if scalars[idx + k] != target[k] { return false }
            }
            return true
        }

        let skPrefix: [UnicodeScalar] = ["s", "k", "-"]
        let arkPrefix: [UnicodeScalar] = ["a", "r", "k", "-"]
        let eyJPrefix: [UnicodeScalar] = ["e", "y", "J"]
        let aizaPrefix: [UnicodeScalar] = ["A", "I", "z", "a"]
        let akiaPrefix: [UnicodeScalar] = ["A", "K", "I", "A"]
        let githubPatPrefix: [UnicodeScalar] = Array("github_pat_".unicodeScalars)
        let bearerPrefix: [UnicodeScalar] = ["b", "e", "a", "r", "e", "r"]

        let skWsLiteral = Array("sk-ws-".unicodeScalars)
        let skProjLiteral = Array("sk-proj-".unicodeScalars)
        let ghpLiteral = Array("ghp_".unicodeScalars)
        let pemBeginPrefix = Array("-----begin ".unicodeScalars)
        let pemEndPrefix = Array("-----end ".unicodeScalars)
        let pemPrivateKeyTag = Array("private key".unicodeScalars)
        let queryKeyLiterals: [[UnicodeScalar]] = [
            Array("api_key=".unicodeScalars),
            Array("access_token=".unicodeScalars),
            Array("refresh_token=".unicodeScalars),
            Array("id_token=".unicodeScalars),
            Array("client_secret=".unicodeScalars),
        ]

        while i < n {
            // 1. sk-... / ark-... (>= 8 chars after prefix)
            if isWordBoundaryBefore(i) && (matchASCIICaseInsensitive(i, skPrefix) || matchASCIICaseInsensitive(i, arkPrefix)) {
                let prefixLen = matchASCIICaseInsensitive(i, skPrefix) ? 3 : 4
                var j = i + prefixLen
                while j < n && isTokenBodyChar(scalars[j]) { j += 1 }
                if j - (i + prefixLen) >= 8 {
                    out += "［已隐藏］"
                    i = j
                    continue
                }
            }

            // 1b. Bare JWT: eyJ...
            if isWordBoundaryBefore(i) && matchExact(i, eyJPrefix) {
                var j = i + 3
                let seg1Start = j
                while j < n && isIdentChar(scalars[j]) { j += 1 }
                if j - seg1Start >= 10, j < n, scalars[j] == "." {
                    j += 1
                    let seg2Start = j
                    while j < n && isIdentChar(scalars[j]) { j += 1 }
                    if j - seg2Start >= 10 {
                        if j < n && scalars[j] == "." {
                            j += 1
                            while j < n && isIdentChar(scalars[j]) { j += 1 }
                        }
                        out += "［已隐藏］"
                        i = j
                        continue
                    }
                }
            }

            // 1c. GitHub tokens: gh[pousr]_ / github_pat_
            if isWordBoundaryBefore(i) {
                var ghPrefixLen: Int?
                if i + 4 <= n && scalars[i] == "g" && scalars[i + 1] == "h" && scalars[i + 3] == "_" {
                    let c = scalars[i + 2]
                    if c == "p" || c == "o" || c == "u" || c == "s" || c == "r" {
                        ghPrefixLen = 4
                    }
                } else if matchExact(i, githubPatPrefix) {
                    ghPrefixLen = githubPatPrefix.count
                }
                if let pLen = ghPrefixLen {
                    var j = i + pLen
                    while j < n && isGitHubTokenChar(scalars[j]) { j += 1 }
                    if j - (i + pLen) >= 16 {
                        out += "［已隐藏］"
                        i = j
                        continue
                    }
                }
            }

            // 1d. Slack tokens: xox[abprs]-
            if isWordBoundaryBefore(i) && i + 5 <= n
                && scalars[i] == "x" && scalars[i + 1] == "o" && scalars[i + 2] == "x" && scalars[i + 4] == "-" {
                let c = scalars[i + 3]
                if c == "a" || c == "b" || c == "p" || c == "r" || c == "s" {
                    var j = i + 5
                    while j < n && isSlackTokenChar(scalars[j]) { j += 1 }
                    if j - (i + 5) >= 10 {
                        out += "［已隐藏］"
                        i = j
                        continue
                    }
                }
            }

            // 1e. Google AIza... / AWS AKIA...
            if isWordBoundaryBefore(i) {
                if matchExact(i, aizaPrefix) {
                    var j = i + 4
                    while j < n && isIdentChar(scalars[j]) { j += 1 }
                    if j - (i + 4) >= 8 {
                        out += "［已隐藏］"
                        i = j
                        continue
                    }
                } else if matchExact(i, akiaPrefix) {
                    var j = i + 4
                    while j < n && isASCIIAlnum(scalars[j]) { j += 1 }
                    if j - (i + 4) >= 8 {
                        out += "［已隐藏］"
                        i = j
                        continue
                    }
                }
            }

            // 2. bearer <non-whitespace>
            if isWordBoundaryBefore(i) && matchASCIICaseInsensitive(i, bearerPrefix) {
                var j = i + bearerPrefix.count
                if j < n && CharacterSet.whitespacesAndNewlines.contains(scalars[j]) {
                    while j < n && CharacterSet.whitespacesAndNewlines.contains(scalars[j]) { j += 1 }
                    let valStart = j
                    while j < n && !isValueStop(scalars[j]) { j += 1 }
                    if j > valStart {
                        out += "［已隐藏］"
                        i = j
                        continue
                    }
                }
            }

            // 2b. Literal Core/src/lib.rs:442-457 markers (case-insensitive, quote-safe)
            if matchASCIICaseInsensitive(i, skWsLiteral) {
                var j = i + skWsLiteral.count
                while j < n && isTokenBodyChar(scalars[j]) { j += 1 }
                out += "［已隐藏］"
                i = j
                continue
            }
            if matchASCIICaseInsensitive(i, skProjLiteral) {
                var j = i + skProjLiteral.count
                while j < n && isTokenBodyChar(scalars[j]) { j += 1 }
                out += "［已隐藏］"
                i = j
                continue
            }
            if matchASCIICaseInsensitive(i, arkPrefix) {
                var j = i + arkPrefix.count
                while j < n && isTokenBodyChar(scalars[j]) { j += 1 }
                out += "［已隐藏］"
                i = j
                continue
            }
            if matchASCIICaseInsensitive(i, ghpLiteral) {
                var j = i + ghpLiteral.count
                while j < n && isGitHubTokenChar(scalars[j]) { j += 1 }
                out += "［已隐藏］"
                i = j
                continue
            }
            if matchASCIICaseInsensitive(i, bearerPrefix)
                && i + bearerPrefix.count < n
                && (scalars[i + bearerPrefix.count] == " "
                    || scalars[i + bearerPrefix.count] == "\t"
                    || scalars[i + bearerPrefix.count] == "\n"
                    || scalars[i + bearerPrefix.count] == "\r") {
                var j = i + bearerPrefix.count + 1
                while j < n && CharacterSet.whitespacesAndNewlines.contains(scalars[j]) { j += 1 }
                while j < n && !isValueStop(scalars[j]) { j += 1 }
                out += "［已隐藏］"
                i = j
                continue
            }
            if matchASCIICaseInsensitive(i, pemBeginPrefix) {
                var foundBeginPK: Int?
                let maxBegin = Swift.min(n - pemPrivateKeyTag.count, i + pemBeginPrefix.count + 24)
                if i + pemBeginPrefix.count <= maxBegin {
                    for k in (i + pemBeginPrefix.count)...maxBegin {
                        let u = scalars[k]
                        if u == "\n" || u == "\r" || u == "\"" || u == "'" || u == "\\" { break }
                        if matchASCIICaseInsensitive(k, pemPrivateKeyTag) {
                            foundBeginPK = k
                            break
                        }
                    }
                }
                if let pkStart = foundBeginPK {
                    var j = pkStart + pemPrivateKeyTag.count
                    while j < n && scalars[j] == "-" { j += 1 }
                    while j < n {
                        let u = scalars[j]
                        if u == "\"" || u == "'" || u == "," || u == "}" || u == "&" {
                            break
                        }
                        if matchASCIICaseInsensitive(j, pemEndPrefix) {
                            var foundEndPK: Int?
                            let maxEnd = Swift.min(n - pemPrivateKeyTag.count, j + pemEndPrefix.count + 24)
                            if j + pemEndPrefix.count <= maxEnd {
                                for k in (j + pemEndPrefix.count)...maxEnd {
                                    let eu = scalars[k]
                                    if eu == "\n" || eu == "\r" || eu == "\"" || eu == "'" || eu == "\\" { break }
                                    if matchASCIICaseInsensitive(k, pemPrivateKeyTag) {
                                        foundEndPK = k
                                        break
                                    }
                                }
                            }
                            if let endPK = foundEndPK {
                                j = endPK + pemPrivateKeyTag.count
                                while j < n && scalars[j] == "-" { j += 1 }
                                break
                            }
                        }
                        if u == "\\" {
                            if j + 1 < n && (scalars[j + 1] == "n" || scalars[j + 1] == "r" || scalars[j + 1] == "t") {
                                j += 2
                                continue
                            }
                            break
                        }
                        if isASCIIAlnum(u) || u == "+" || u == "/" || u == "=" || u == "-"
                            || u == " " || u == "\t" || u == "\n" || u == "\r" {
                            j += 1
                        } else {
                            break
                        }
                    }
                    out += "［已隐藏］"
                    i = j
                    continue
                }
            }
            var matchedQueryLen: Int?
            for lit in queryKeyLiterals where matchASCIICaseInsensitive(i, lit) {
                matchedQueryLen = lit.count
                break
            }
            if let qLen = matchedQueryLen {
                var j = i + qLen
                while j < n && !isValueStop(scalars[j]) { j += 1 }
                out += "［已隐藏］"
                i = j
                continue
            }

            out.unicodeScalars.append(scalars[i])
            i += 1
        }
        return out
    }

    private static let spokenCredentialRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:密码|口令|验证码|密钥|\b(?:passcode|passwd|password))(?:(?:\s*(?:就是|是|为|就|叫|改成|设成|换成|等于)(?:\s*[:：=]\s*|\s*)|\s+is(?:\s*[:：=]\s*|\s+)|\s*[:：=]\s*)|\s+)([A-Za-z0-9!@#$%^&*_.\-]{4,}|[零〇一二两三四五六七八九十幺]{4,})"#,
        options: [.caseInsensitive]
    )
    private static let compactVerifyCodeRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"验证码\s*(\d{4,8}|[零〇一二两三四五六七八九十幺]{4,8})"#
    )
    private static let nonSecretStatusWords: Set<String> = [
        "invalid", "incorrect", "wrong", "required", "expired", "empty",
        "error", "failed", "settings", "reset", "null", "none", "missing",
        "changed", "updated"
    ]

    /// Layer B firewall: applied ONLY at persistence & diagnostic output sinks.
    /// Runs Layer A (`redacted`) first, then masks spoken Chinese/English credential phrases
    /// while preserving non-secret status messages (e.g. "password is invalid").
    var redactedForLog: String {
        let base = self.redacted
        guard !base.isEmpty else { return base }
        let mutable = NSMutableString(string: base)

        if let regex = Self.spokenCredentialRegex {
            let fullRange = NSRange(location: 0, length: mutable.length)
            let matches = regex.matches(in: base, range: fullRange)
            for match in matches.reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                let valueRange = match.range(at: 1)
                guard valueRange.location != NSNotFound, valueRange.length > 0 else { continue }
                let captured = mutable.substring(with: valueRange)
                let normalized = captured.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if Self.nonSecretStatusWords.contains(normalized) {
                    continue
                }
                mutable.replaceCharacters(in: valueRange, with: "［已隐藏］")
            }
        }

        if let regex = Self.compactVerifyCodeRegex {
            let current = mutable as String
            let fullRange = NSRange(location: 0, length: mutable.length)
            let matches = regex.matches(in: current, range: fullRange)
            for match in matches.reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                let valueRange = match.range(at: 1)
                guard valueRange.location != NSNotFound, valueRange.length > 0 else { continue }
                mutable.replaceCharacters(in: valueRange, with: "［已隐藏］")
            }
        }

        return mutable as String
    }

    var compact: String { String(split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(120)) }
}

struct UnitPoint: Codable, Equatable, Sendable {
    let x: UInt16
    let y: UInt16
    init(_ x: UInt16, _ y: UInt16) { self.x = x; self.y = y }
    func global(in bounds: CGRect) -> CGPoint {
        CGPoint(x: cpt_map(x, bounds.minX, bounds.width), y: cpt_map(y, bounds.minY, bounds.height))
    }
    init(_ point: CGPoint, in bounds: CGRect) {
        func unit(_ value: CGFloat) -> UInt16 { UInt16(min(1000,max(0,(1000 * value).rounded()))) }
        x = unit((point.x - bounds.minX) / max(1, bounds.width))
        y = unit((point.y - bounds.minY) / max(1, bounds.height))
    }
}

enum SpeedProfile: String, Codable, Sendable {
    case standard
    case ultraFast

    static let current: SpeedProfile = .ultraFast
}

enum Kind: String, Codable, Sendable, CaseIterable {
    case click, clickElement = "click_element", move, confirm, release, mouseDown = "mouse_down", mouseUp = "mouse_up", drag, follow, scroll, inspect, key, text, search, activate, close, wait, done, ask, annotate, clearAnnotations = "clear_annotations", shell, stroke
    case readPage = "read_page"
    case recallMemory = "recall_memory"
    case draftFromMemory = "draft_from_memory"
    case pasteText = "paste_text"
    case pasteTable = "paste_table"
}

enum CloseTarget: String, Codable, Equatable, Sendable, CaseIterable {
    case tab, window, app
    var menuIntent: MenuIntent {
        switch self {
        case .tab: return .closeTab
        case .window: return .closeWindow
        case .app: return .quit
        }
    }
    var title: String { menuIntent.description }
}

enum RiskLevel: String, Codable, Sendable {
    case low, medium, high
    var label: String {
        switch self {
        case .low: return "低风险"
        case .medium: return "中风险"
        case .high: return "高风险"
        }
    }
}

enum AnnotationShape: String, Codable, Sendable {
    case box, circle, arrow, underline
}

struct AnnotationItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let rect: CGRect
    let shape: AnnotationShape
    let label: String
    let createdAt: Date
    let textRange: Bool
    // Geometry only. Revalidate the disambiguating line before showing a mark.
    let contextRect: CGRect?
    var color: String?
    let markID: String?
    let stay: String?
    let fromPoint: CGPoint?
    let toPoint: CGPoint?
    let windowID: CGWindowID?
    let ownerPID: pid_t?

    init(id: UUID = UUID(), rect: CGRect, shape: AnnotationShape = .box, label: String = "", createdAt: Date = Date(),
         textRange: Bool = false, contextRect: CGRect? = nil,
         color: String? = nil, markID: String? = nil, stay: String? = nil,
         fromPoint: CGPoint? = nil, toPoint: CGPoint? = nil,
         windowID: CGWindowID? = nil, ownerPID: pid_t? = nil) {
        self.contextRect = contextRect
        self.textRange = textRange
        self.id = id
        self.rect = rect
        self.shape = shape
        self.label = SensitivePayloadFilter.redact(label).redacted
        self.createdAt = createdAt
        self.color = color
        self.markID = markID
        self.stay = stay
        self.fromPoint = fromPoint
        self.toPoint = toPoint
        self.windowID = windowID
        self.ownerPID = ownerPID
    }
}

enum BackgroundCommand: Equatable, Sendable {
    case on(color: String)
    case off
    case move(point: UnitPoint)
    case down
    case up
}

enum SelectionCommand: Equatable, Sendable {
    case copy
    case cut
    case paste(point: UnitPoint?)
}

enum DrawingPrimitive: Equatable, Sendable {
    case line(from: UnitPoint, to: UnitPoint, color: String, size: Double, speed: Double?)
    case polyline(points: [UnitPoint], color: String, size: Double, speed: Double?)
    case rectangle(rect: CGRect, color: String, size: Double, speed: Double?)
    case circle(center: UnitPoint, radius: Double, color: String, size: Double, speed: Double?)
    case arc(center: UnitPoint, radius: Double, startAngle: Double, endAngle: Double, color: String, size: Double, speed: Double?)
    case arrow(from: UnitPoint, to: UnitPoint, color: String, size: Double, speed: Double?)
    case text1(point: UnitPoint, text: String, color: String, size: Double)
    case background(BackgroundCommand)
    case erase(point: UnitPoint)
    case selection(SelectionCommand)
    case clear

    func annotationItem(in bounds: CGRect) -> AnnotationItem? {
        guard bounds.width >= 1, bounds.height >= 1 else { return nil }
        switch self {
        case let .rectangle(rect, color, _, _):
            let px = bounds.minX + bounds.width * rect.minX / 1000.0
            let py = bounds.minY + bounds.height * rect.minY / 1000.0
            let rw = max(18, bounds.width * rect.width / 1000.0)
            let rh = max(18, bounds.height * rect.height / 1000.0)
            return AnnotationItem(rect: CGRect(x: px, y: py, width: rw, height: rh), shape: .box, label: "", color: color)
        case let .circle(center, radius, color, _, _):
            let cx = cpt_map(center.x, bounds.minX, bounds.width)
            let cy = cpt_map(center.y, bounds.minY, bounds.height)
            let rPx = max(9, min(bounds.width, bounds.height) * CGFloat(radius) / 1000.0)
            return AnnotationItem(rect: CGRect(x: cx - rPx, y: cy - rPx, width: rPx * 2, height: rPx * 2), shape: .circle, label: "", color: color)
        case let .arrow(from, to, color, _, _):
            let fx = cpt_map(from.x, bounds.minX, bounds.width)
            let fy = cpt_map(from.y, bounds.minY, bounds.height)
            let tx = cpt_map(to.x, bounds.minX, bounds.width)
            let ty = cpt_map(to.y, bounds.minY, bounds.height)
            return AnnotationItem(
                rect: CGRect(x: tx - 36, y: ty - 36, width: 72, height: 72),
                shape: .arrow,
                label: "",
                color: color,
                fromPoint: CGPoint(x: fx, y: fy),
                toPoint: CGPoint(x: tx, y: ty)
            )
        case let .text1(point, text, color, _):
            let px = cpt_map(point.x, bounds.minX, bounds.width)
            let py = cpt_map(point.y, bounds.minY, bounds.height)
            return AnnotationItem(rect: CGRect(x: px - 36, y: py - 36, width: 72, height: 72), shape: .box, label: SensitivePayloadFilter.redact(text).redacted, color: color)
        default:
            return nil
        }
    }
}

enum DecodedCommand: Equatable, Sendable {
    case action(Action)
    case drawing(DrawingPrimitive)
    case speech(String)
    case replyUI(ReplyUISpec)
}

enum CompletionClaim: String, Codable, Sendable {
    case verified, progress, replan, unverified
    case ambientIgnored = "ambient_ignored"
}

struct Action: Codable, Equatable, Sendable {
    let kind: Kind
    var x: UInt16?
    var y: UInt16?
    var w: UInt16?
    var h: UInt16?
    var shape: String?
    var label: String?
    var id: Int?
    var count: Int?
    var button: String?
    var from: UnitPoint?
    var to: UnitPoint?
    var duration_ms: Int?
    var dx: Int?
    var dy: Int?
    var keys: [String]?
    var text: String?
    var app: String?
    var close_target: String?
    var scope: ModelSearchScope?
    var closeTarget: CloseTarget? {
        kind == .close ? close_target.flatMap { CloseTarget(rawValue: $0.trimmed.lowercased()) } : nil
    }
    var site: String?
    var ms: Int?
    var summary: String?
    var completion: CompletionClaim?
    var evidence: String?
    var remaining: String?
    var question: String?
    var decision_required: Bool?
    var relative: Bool?
    var speed: Double?
    var color: String?
    var command: String?
    var timeout_s: Int?
    var cwd: String?
    var points: [UnitPoint]?
    var smooth: Bool?
    var hold_end_ms: Int?
    var hold: Bool?
    var hold_ms: Int?
    var mark_id: String?
    var stay: String?
    var mode: String?
    var maxScreens: Int?
    var extractTables: Bool?
    var goal: String?
    var query: String?
    var pageRef: String?
    var tableRef: String?
    var draftRef: String?
    var section: String?
    var limit: Int?
    var instruction: String?
    var pageRefs: [String]?
    var outputFormat: String?
    var maxTokens: Int?
    var clearFirst: Bool?
    var rows: [[String]]?
    var tsv: String?
    var includeHeaders: Bool?

    enum CodingKeys: String, CodingKey {
        case kind, x, y, w, h, shape, label, id, count, button, from, to, duration_ms
        case dx, dy, keys, text, app, close_target, scope, site, ms, summary
        case completion, evidence, remaining, question, decision_required
        case relative, speed, color, command, timeout_s, cwd, points, smooth
        case hold_end_ms, hold, hold_ms, mark_id, stay
        case mode
        case maxScreens = "max_screens"
        case extractTables = "extract_tables"
        case goal, query
        case pageRef = "page_ref"
        case tableRef = "table_ref"
        case draftRef = "draft_ref"
        case section, limit, instruction
        case pageRefs = "page_refs"
        case outputFormat = "output_format"
        case maxTokens = "max_tokens"
        case clearFirst = "clear_first"
        case rows, tsv
        case includeHeaders = "include_headers"
    }

    var point: UnitPoint? {
        if kind == .move, relative == true { return nil }
        if let x, let y { return UnitPoint(x,y) }
        return from ?? points?.first
    }
    var endPoint: UnitPoint? {
        to ?? points?.last
    }
    var isVisualTap:Bool {
        kind == .click && id==nil && point != nil && (count ?? 1)==1 &&
            (button==nil || button=="left")
    }
    var effect: Bool {
        switch kind {
        case .move, .release, .inspect, .wait, .done, .ask, .annotate, .clearAnnotations,
             .recallMemory, .draftFromMemory:
            return false
        case .readPage:
            return mode?.trimmed.lowercased() == "full"
        default:
            return true
        }
    }
    var isAnnotation: Bool { kind == .annotate || kind == .clearAnnotations }
    private static let printableKeyTokens: Set<String> = [
        "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M",
        "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z",
        "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
        "[", "]", "-", "=", ",", ".", "/", ";", "'", "`", "\\",
        "MINUS", "EQUAL", "COMMA", "PERIOD", "SLASH", "SEMICOLON",
        "APOSTROPHE", "GRAVE", "BACKSLASH", "LEFTBRACKET", "RIGHTBRACKET"
    ]
    var isPrintableCharacterKey: Bool {
        guard kind == .key, let keys, !keys.isEmpty else { return false }
        let norm = keys.map { $0.trimmed.uppercased() }.filter { !$0.isEmpty }
        if norm.count == 1 {
            return Self.printableKeyTokens.contains(norm[0])
        }
        if norm.count == 2 {
            return norm[0] == "SHIFT" && Self.printableKeyTokens.contains(norm[1])
        }
        return false
    }
    var isPasteShortcut: Bool {
        guard kind == .key, let keys, keys.count >= 2 else { return false }
        let norm = keys.map { $0.trimmed.uppercased() }.filter { !$0.isEmpty }
        guard norm.count >= 2, norm.last == "V" else { return false }
        let mods = norm.dropLast()
        let allowedMods: Set<String> = ["CMD", "COMMAND", "SHIFT", "ALT", "OPT", "OPTION"]
        guard mods.allSatisfy({ allowedMods.contains($0) }) else { return false }
        return mods.contains("CMD") || mods.contains("COMMAND")
    }
    var mutatesTerminalLine: Bool {
        if kind == .text {
            return !(text ?? "").isEmpty
        }
        guard kind == .key, let keys, !keys.isEmpty else { return false }
        if isPrintableCharacterKey || isPasteShortcut { return true }
        let norm = keys.map { $0.trimmed.uppercased() }.filter { !$0.isEmpty }
        return norm.count == 1 && ["BACKSPACE", "DELETE", "FORWARD_DELETE", "SPACE"].contains(norm[0])
    }
    var desc: String {
        desc(coordinateSpace: .norm1000, imageSize: nil)
    }
    func desc(coordinateSpace: ProviderCapabilities.CoordinateSpace, imageSize: CGSize?) -> String {
        func formatPoint(_ u: UInt16, _ v: UInt16) -> String {
            if coordinateSpace == .imagePixels, let sz = imageSize,
               sz.width.isFinite, sz.height.isFinite, sz.width > 0, sz.height > 0 {
                let px = Int((Double(u) / 1000.0 * Double(sz.width)).rounded())
                let py = Int((Double(v) / 1000.0 * Double(sz.height)).rounded())
                return "(\(px), \(py))"
            }
            return "(\(u), \(v))"
        }
        switch kind {
        case .click:
            let btn = button == "right" ? "右键" : (button == "middle" ? "中键" : "")
            return "\(btn)\(count == 2 ? "双击" : count == 3 ? "三击" : "点击") \(formatPoint(x ?? 0, y ?? 0))"
        case .clickElement: return "点击控件 #\(id ?? 0)"
        case .move:
            if relative == true {
                return "相对移动 (\(dx ?? 0), \(dy ?? 0))"
            }
            return "移动指针 \(formatPoint(x ?? 0, y ?? 0))"
        case .confirm: return "按住确认 \(ms ?? 0)ms \(formatPoint(x ?? 0, y ?? 0))"
        case .release: return "释放按键"
        case .mouseDown: return "按下鼠标 \(formatPoint(x ?? 0, y ?? 0))"
        case .mouseUp: return "松开鼠标 \(formatPoint(x ?? 0, y ?? 0))"
        case .drag: return "拖动到 \(formatPoint(to?.x ?? 0, to?.y ?? 0))"
        case .follow:
            let mode = (hold == false) ? "悬停跟随" : "持续跟随"
            if let label, !label.trimmed.isEmpty {
                return "\(mode)「\(SensitivePayloadFilter.redact(label.trimmed).redacted)」\(formatPoint(x ?? 0, y ?? 0))"
            }
            return "\(mode) \(formatPoint(x ?? 0, y ?? 0))"
        case .stroke:
            let count = points?.count ?? 0
            if let last = points?.last {
                return "路径拖动 \(count) 点至 \(formatPoint(last.x, last.y))"
            }
            return "路径拖动 \(count) 点"
        case .scroll: return "滚动页面 (\(dx ?? 0), \(dy ?? 0))"
        case .inspect:
            if let w, let h, w > 0, h > 0 {
                return "检查区域 \(formatPoint(x ?? 0, y ?? 0)) (\(w)×\(h))"
            }
            return "检查位置 \(formatPoint(x ?? 0, y ?? 0))"
        case .key:
            let combo = (keys ?? []).joined(separator: " + ")
            if let hold_ms, hold_ms > 0 {
                return "按住 \(combo) \(hold_ms)ms"
            }
            return "按下 " + combo
        case .text: return "输入文字 · \((text ?? "").count) 字"
        case .search: return scope?.title ?? "应用内搜索"
        case .activate: return "切换到 " + (app ?? "")
        case .close:
            let base = closeTarget?.title ?? "关闭窗口"
            return (app?.trimmed.isEmpty == false) ? "\(base)（\(app ?? "")）" : base
        case .wait: return "等待 \(ms ?? 0) 毫秒"
        case .done: return summary.map { SensitivePayloadFilter.redact($0).redacted } ?? "已完成"
        case .ask: return question.map { SensitivePayloadFilter.redact($0).redacted } ?? "等待补充"
        case .annotate: return "标注" + ((label?.isEmpty == false) ? "「\(SensitivePayloadFilter.redact(label ?? "").redacted)」" : " \(formatPoint(x ?? 0, y ?? 0))")
        case .clearAnnotations:
            if let mid = mark_id?.trimmed, !mid.isEmpty, mid.lowercased() != "all" {
                return "清除标注 \(SensitivePayloadFilter.redact(mid).redacted)"
            }
            return "清除标注"
        case .shell:
            let preview = String(SensitivePayloadFilter.redact(command ?? "").redacted.compact.prefix(64))
            return preview.isEmpty ? "执行本地命令" : "执行命令：\(preview)"
        case .readPage:
            if let g = goal?.trimmed, !g.isEmpty {
                return "读取页面：\(SensitivePayloadFilter.redact(g).redacted)"
            }
            return mode?.trimmed.lowercased() == "full" ? "全文读取当前页面" : "读取当前页面"
        case .recallMemory:
            if let q = query?.trimmed, !q.isEmpty {
                return "检索记忆：\(SensitivePayloadFilter.redact(q).redacted)"
            }
            let ref = [pageRef, tableRef, draftRef, section].compactMap { $0?.trimmed }.first { !$0.isEmpty }
            return ref.map { "读取记忆（\(SensitivePayloadFilter.redact($0).redacted)）" } ?? "检索页面与草稿记忆"
        case .draftFromMemory:
            let fmt = outputFormat?.trimmed.lowercased() ?? "text"
            return "基于记忆生成\(fmt == "table" ? "表格" : "内容")"
        case .pasteText:
            let countLabel = text.map { "\($0.count) 字" } ?? "草稿"
            if let x, let y {
                return "整段粘贴（\(countLabel)）\(formatPoint(x, y))"
            }
            return "整段粘贴（\(countLabel)）"
        case .pasteTable:
            let sizeLabel = rows.map { "\($0.count) 行" } ?? (tableRef?.trimmed ?? "表格")
            if let x, let y {
                return "整表粘贴（\(SensitivePayloadFilter.redact(sizeLabel).redacted)）\(formatPoint(x, y))"
            }
            return "整表粘贴（\(SensitivePayloadFilter.redact(sizeLabel).redacted)）"
        }
    }
    var symbol: String {
        switch kind {
        case .click, .clickElement, .confirm, .mouseDown, .mouseUp: return "cursorarrow.click"
        case .move: return "cursorarrow.motionlines"
        case .release: return "hand.raised"
        case .drag, .stroke: return "hand.draw"
        case .follow: return "target"
        case .scroll: return "scroll"
        case .inspect: return "viewfinder"
        case .key: return "keyboard"
        case .text: return "text.cursor"
        case .search: return "magnifyingglass"
        case .activate: return "macwindow.on.rectangle"
        case .close: return "xmark.circle"
        case .wait: return "hourglass"
        case .shell: return "terminal"
        case .done: return "checkmark.circle"
        case .ask: return "questionmark.bubble"
        case .annotate: return "rectangle.dashed"
        case .clearAnnotations: return "eraser"
        case .readPage: return "doc.text.magnifyingglass"
        case .recallMemory: return "tray.full"
        case .draftFromMemory: return "doc.text"
        case .pasteText: return "doc.on.clipboard"
        case .pasteTable: return "tablecells"
        }
    }
    func annotationItem(in bounds: CGRect) -> AnnotationItem? {
        guard kind == .annotate, bounds.width >= 1, bounds.height >= 1 else { return nil }
        let lowerShape = (shape ?? "box").trimmed.lowercased()
        let mappedShape = (lowerShape == "rectangle" || lowerShape == "rect") ? "box" : lowerShape
        let parsedShape = AnnotationShape(rawValue: mappedShape) ?? .box
        let cleanLabel = SensitivePayloadFilter.redact(label ?? "").redacted
        let cleanColor = color.flatMap { s -> String? in
            let t = s.trimmed.lowercased()
            return t.isEmpty ? nil : t
        }
        let cleanMarkID = mark_id.flatMap { s -> String? in
            let t = s.trimmed
            return t.isEmpty ? nil : SensitivePayloadFilter.redact(t).redacted
        }
        let cleanStay = stay.flatMap { s -> String? in
            let t = s.trimmed.lowercased()
            return t.isEmpty ? nil : t
        }
        if let from, let to {
            let fromPt = from.global(in: bounds)
            let toPt = to.global(in: bounds)
            guard fromPt.x.isFinite, fromPt.y.isFinite, toPt.x.isFinite, toPt.y.isFinite else { return nil }
            let rect: CGRect
            if let x, let y, (w ?? 0) > 0 || (h ?? 0) > 0 {
                let px = cpt_map(x, bounds.minX, bounds.width)
                let py = cpt_map(y, bounds.minY, bounds.height)
                guard px.isFinite, py.isFinite else { return nil }
                let nw = w ?? 0
                let nh = h ?? 0
                let rw = nw > 0 ? max(18, bounds.width * CGFloat(nw) / 1000.0) : 72
                let rh = nh > 0 ? max(18, bounds.height * CGFloat(nh) / 1000.0) : 72
                rect = CGRect(x: px, y: py, width: rw, height: rh)
            } else {
                let minX = min(fromPt.x, toPt.x)
                let minY = min(fromPt.y, toPt.y)
                let rw = max(24, abs(toPt.x - fromPt.x))
                let rh = max(24, abs(toPt.y - fromPt.y))
                rect = CGRect(x: minX, y: minY, width: rw, height: rh)
            }
            return AnnotationItem(
                rect: rect,
                shape: parsedShape,
                label: cleanLabel,
                color: cleanColor,
                markID: cleanMarkID,
                stay: cleanStay,
                fromPoint: fromPt,
                toPoint: toPt
            )
        }
        guard let x, let y else { return nil }
        let px = cpt_map(x, bounds.minX, bounds.width)
        let py = cpt_map(y, bounds.minY, bounds.height)
        guard px.isFinite, py.isFinite else { return nil }
        let nw = w ?? 0
        let nh = h ?? 0
        let rect: CGRect
        if nw > 0 || nh > 0 {
            let rw = nw > 0 ? max(18, bounds.width * CGFloat(nw) / 1000.0) : 72
            let rh = nh > 0 ? max(18, bounds.height * CGFloat(nh) / 1000.0) : 72
            rect = CGRect(x: px, y: py, width: rw, height: rh)
        } else {
            rect = CGRect(x: px - 36, y: py - 36, width: 72, height: 72)
        }
        return AnnotationItem(
            rect: rect,
            shape: parsedShape,
            label: cleanLabel,
            color: cleanColor,
            markID: cleanMarkID,
            stay: cleanStay
        )
    }
    func target(in frame: Observation) throws -> CGPoint? {
        if let id {
            guard let item = frame.ax.items.first(where: { $0.id == id }) else { throw DiveError("控件已失效，需要重新观察。") }
            return item.frame.center
        }
        return point?.global(in: frame.bounds)
    }
    func evidence(in frame: Observation) -> String {
        evidence(in: frame, coordinateSpace: .norm1000)
    }
    func evidence(in frame: Observation, coordinateSpace: ProviderCapabilities.CoordinateSpace) -> String {
        let actionDesc = desc(
            coordinateSpace: coordinateSpace,
            imageSize: CGSize(width: frame.picture.image.width, height: frame.picture.image.height)
        )
        if let id, let label = frame.ax.items.first(where: { $0.id == id })?.label, !label.isEmpty {
            return "\(actionDesc)「\(SensitivePayloadFilter.redact(label).redacted)」"
        }
        if kind == .shell, let command {
            return "执行命令「\(String(SensitivePayloadFilter.redact(command).redacted.compact.prefix(160)))」"
        }
        if let text { return "输入「\(String(SensitivePayloadFilter.redact(text).redacted.prefix(240)))」" }
        return actionDesc
    }
}

struct LocalReview: Encodable {
    let action: Action
    let bundle: String
    let role: String
    let label: String
    let secure: Bool
    let strict: Bool
    let expected_app: Bool
    let explicit_text: Bool
    let unverified_terminal: Bool
    let turbo_unrestricted: Bool

    init(action: Action, bundle: String, role: String, label: String, secure: Bool, strict: Bool,
         expected_app: Bool, explicit_text: Bool, unverified_terminal: Bool = false,
         turbo_unrestricted: Bool = false) {
        self.action = action
        self.bundle = bundle
        self.role = role
        self.label = label
        self.secure = secure
        self.strict = strict
        self.expected_app = expected_app
        self.explicit_text = explicit_text
        self.unverified_terminal = unverified_terminal
        self.turbo_unrestricted = turbo_unrestricted
    }
}

struct Review: Decodable {
    enum Decision: String, Decodable { case allow, confirm, block }
    let decision: Decision
    let reason: String
    let risk: RiskLevel?
    var effectiveRisk: RiskLevel { risk ?? .medium }
}

enum Core {
    private static func call<T: Decodable>(_ data: Data, _ type: T.Type, review: Bool) throws -> T {
        try data.withUnsafeBytes { buffer in
            let base = buffer.bindMemory(to: UInt8.self).baseAddress
            guard let ptr = review ? cpt_review(base, buffer.count) : cpt_validate(base, buffer.count) else {
                throw DiveError("动作长度超出限制。")
            }
            defer { cpt_free(ptr) }
            return try JSONDecoder().decode(type, from: Data(bytes: ptr, count: strlen(ptr)))
        }
    }
    static func parse(_ arguments: String) throws -> Action {
        struct Result: Decodable { let action: Action?; let error: String? }
        let result = try call(Data(arguments.utf8), Result.self, review: false)
        guard let action = result.action else { throw ModelFormatError(description:result.error ?? "无法解析动作。") }
        return action
    }
    static func review(_ context: LocalReview) throws -> Review {
        try call(JSONEncoder().encode(context), Review.self, review: true)
    }
    static func change(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        return a.withUnsafeBufferPointer { x in b.withUnsafeBufferPointer { y in
            cpt_delta(x.baseAddress, y.baseAddress, x.count)
        }}
    }
}

extension CGRect {
    var center: CGPoint { CGPoint(x:midX, y:midY) }
    func close(to other: CGRect, tolerance: CGFloat = 2) -> Bool {
        abs(minX - other.minX) <= tolerance && abs(minY - other.minY) <= tolerance &&
        abs(width - other.width) <= tolerance && abs(height - other.height) <= tolerance
    }
}

struct Picture: @unchecked Sendable {
    static let sampleWidth = 320
    static let sampleHeight = 200
    let image: CGImage
    let sample: [UInt8]
    private let quality: Double
    private let encoding = Encoding()

    /// Local gestures, OCR and ActionFeedback polling only use pixels/luma.
    /// Lazily encode and cache JPEG (and its base64 data URL) only when a model actually needs the frame.
    private final class Encoding: @unchecked Sendable {
        private static let dataURLPrefix = "data:image/jpeg;base64,"
        private let cacheLock = NSLock()
        private let encodeLock = NSLock()
        private var value: Data?
        private var dataURLValue: String?
        private var compactValue: (maxLongEdge: Int, qualityMilli: Int, data: Data)?

        var cached: Data? { cacheLock.withLock { value } }
        var cachedDataURL: String? { cacheLock.withLock { dataURLValue } }

        func data(_ encode: () throws -> Data) throws -> Data {
            if let existing = cached { return existing }
            return try encodeLock.withLock {
                if let existing = cacheLock.withLock({ value }) {
                    return existing
                }
                let data = try encode()
                cacheLock.withLock { value = data }
                return data
            }
        }

        func dataURL(_ encode: () throws -> Data) throws -> String {
            if let existing = cachedDataURL { return existing }
            return try encodeLock.withLock {
                if let existing = cacheLock.withLock({ dataURLValue }) {
                    return existing
                }
                let jpegData: Data
                if let existingData = cacheLock.withLock({ value }) {
                    jpegData = existingData
                } else {
                    let encoded = try encode()
                    cacheLock.withLock { value = encoded }
                    jpegData = encoded
                }
                let url = Self.dataURLPrefix + jpegData.base64EncodedString()
                cacheLock.withLock { dataURLValue = url }
                return url
            }
        }

        func compactData(maxLongEdge: Int, qualityMilli: Int, encode: () -> Data?) -> Data? {
            if let hit = cacheLock.withLock({
                compactValue.flatMap { $0.maxLongEdge == maxLongEdge && $0.qualityMilli == qualityMilli ? $0.data : nil }
            }) {
                return hit
            }
            return encodeLock.withLock {
                if let hit = cacheLock.withLock({
                    compactValue.flatMap { $0.maxLongEdge == maxLongEdge && $0.qualityMilli == qualityMilli ? $0.data : nil }
                }) {
                    return hit
                }
                guard let encoded = encode(), !encoded.isEmpty else { return nil }
                cacheLock.withLock {
                    compactValue = (maxLongEdge: maxLongEdge, qualityMilli: qualityMilli, data: encoded)
                }
                return encoded
            }
        }
    }

    var cachedJPEG: Data? { encoding.cached }
    var cachedJPEGDataURL: String? { encoding.cachedDataURL }
    func encodedJPEG() throws -> Data {
        try encoding.data { try encodeJPEG() }
    }
    var jpeg: Data {
        (try? encodedJPEG()) ?? Data()
    }
    var jpegDataURL: String {
        (try? encoding.dataURL { try encodeJPEG() }) ?? "data:image/jpeg;base64,"
    }
    func warmJPEG() {
        guard encoding.cached == nil || encoding.cachedDataURL == nil else { return }
        _ = try? encoding.dataURL { try encodeJPEG() }
    }
    @discardableResult
    func prewarmJPEG(priority: TaskPriority = .userInitiated) -> Task<Void, Never> {
        if encoding.cached != nil && encoding.cachedDataURL != nil {
            return Task {}
        }
        return Task.detached(priority: priority) {
            self.warmJPEG()
        }
    }
    func warmJPEGAsync(priority: TaskPriority = .userInitiated) async {
        if encoding.cached != nil && encoding.cachedDataURL != nil { return }
        await Task.detached(priority: priority) {
            self.warmJPEG()
        }.value
    }

    func compactScaledJPEG(maxLongEdge: Int = 768, quality: CGFloat = 0.62) -> Data {
        guard maxLongEdge > 0, image.width > 0, image.height > 0,
              max(image.width, image.height) > maxLongEdge else {
            return self.jpeg
        }
        let normalizedQuality = quality.isFinite ? min(1.0, max(0.0, quality)) : 0.62
        let qualityMilli = Int((normalizedQuality * 1000).rounded())
        if let scaled = encoding.compactData(maxLongEdge: maxLongEdge, qualityMilli: qualityMilli, encode: {
            encodeCompactScaledJPEG(maxLongEdge: maxLongEdge, quality: CGFloat(qualityMilli) / 1000.0)
        }) {
            return scaled
        }
        return self.jpeg
    }

    init(_ image: CGImage, quality: Double = 0.72) throws {
        try self.init(image, quality: quality, precomputedSample: nil)
    }

    init(_ image: CGImage, quality: Double = 0.72, precomputedSample: [UInt8]?) throws {
        self.image = image
        self.quality = quality
        if let pre = precomputedSample, pre.count == Self.sampleWidth * Self.sampleHeight {
            sample = pre
        } else {
            sample = try Self.luma(image, width: Self.sampleWidth, height: Self.sampleHeight)
        }
    }

    private static func encodeJPEGData(_ cgImage: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw DiveError("无法启动图像编码器。")
        }
        CGImageDestinationAddImage(writer, cgImage, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw DiveError("画面编码失败。") }
        return data as Data
    }

    private func encodeJPEG() throws -> Data {
        try Self.encodeJPEGData(image, quality: quality)
    }

    private func encodeCompactScaledJPEG(maxLongEdge: Int, quality: CGFloat) -> Data? {
        let target = DesktopCapture.dimensions(
            CGRect(x: 0, y: 0, width: image.width, height: image.height),
            limit: maxLongEdge
        )
        let (rawRowBytes, rowOverflow) = target.width.multipliedReportingOverflow(by: 4)
        let (totalBytes, totalOverflow) = target.height.multipliedReportingOverflow(by: rawRowBytes)
        guard target.width > 0, target.height > 0,
              !rowOverflow, !totalOverflow, rawRowBytes > 0, totalBytes > 0 else {
            return nil
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let scaledCG: CGImage = withExtendedLifetime(colorSpace, {
            var format = vImage_CGImageFormat(
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                colorSpace: Unmanaged.passUnretained(colorSpace),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                version: 0,
                decode: nil,
                renderingIntent: .defaultIntent
            )
            var src = vImage_Buffer()
            let initErr = vImageBuffer_InitWithCGImage(&src, &format, nil, image, vImage_Flags(kvImageNoFlags))
            guard initErr == kvImageNoError, src.data != nil else {
                if src.data != nil { free(src.data) }
                return nil
            }
            defer {
                if src.data != nil { free(src.data) }
            }

            var dst = vImage_Buffer()
            let dstErr = vImageBuffer_Init(&dst, vImagePixelCount(target.height), vImagePixelCount(target.width), 32, vImage_Flags(kvImageNoFlags))
            guard dstErr == kvImageNoError, dst.data != nil else {
                if dst.data != nil { free(dst.data) }
                return nil
            }
            var ownsDst = true
            defer {
                if ownsDst && dst.data != nil { free(dst.data) }
            }

            guard src.data != nil, dst.data != nil else {
                return nil
            }
            let scaleErr = vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
            guard scaleErr == kvImageNoError else {
                return nil
            }

            var createErr = kvImageNoError
            let unmanaged = vImageCreateCGImageFromBuffer(
                &dst,
                &format,
                nil,
                nil,
                vImage_Flags(kvImageNoAllocate),
                &createErr
            )
            guard createErr == kvImageNoError, let cg = unmanaged?.takeRetainedValue() else {
                return nil
            }
            ownsDst = false
            return cg
        }) else {
            return nil
        }

        return try? Self.encodeJPEGData(scaledCG, quality: Double(quality))
    }
    static func luma(_ cg: CGImage, width: Int, height: Int) throws -> [UInt8] {
        let (dstPixels, dstOverflow) = width.multipliedReportingOverflow(by: height)
        guard width > 0, height > 0, !dstOverflow, dstPixels > 0 else {
            throw DiveError("无法核对画面。")
        }
        let srcW = cg.width
        let srcH = cg.height
        let (srcPixels, srcOverflow) = srcW.multipliedReportingOverflow(by: srcH)
        if srcW >= 4, srcH >= 4, width >= 4, height >= 4, !srcOverflow, srcPixels > 0 {
            @inline(__always)
            func matrixAndScale(srcBGRA: inout vImage_Buffer) -> [UInt8]? {
                // Full-range sRGB ITU-R BT.709 Y' = 0.2126*R' + 0.7152*G' + 0.0722*B'
                // matching DisplayFrameRing.extractLuma320x200 on 420f Plane 0.
                var matrix: [Int16] = [722, 7152, 2126, 0]
                if srcW == width && srcH == height {
                    var matErr: vImage_Error = kvImageNoError
                    let out = [UInt8](unsafeUninitializedCapacity: dstPixels) { buf, count in
                        var dst = vImage_Buffer(
                            data: buf.baseAddress,
                            height: vImagePixelCount(height),
                            width: vImagePixelCount(width),
                            rowBytes: width
                        )
                        matErr = vImageMatrixMultiply_ARGB8888ToPlanar8(
                            &srcBGRA, &dst, &matrix, 10000, nil, 5000, vImage_Flags(kvImageNoFlags)
                        )
                        count = (matErr == kvImageNoError) ? dstPixels : 0
                    }
                    return matErr == kvImageNoError ? out : nil
                }

                let fullLumaPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: srcPixels)
                defer { fullLumaPtr.deallocate() }
                var lumaBuf = vImage_Buffer(
                    data: fullLumaPtr,
                    height: vImagePixelCount(srcH),
                    width: vImagePixelCount(srcW),
                    rowBytes: srcW
                )
                let matErr = vImageMatrixMultiply_ARGB8888ToPlanar8(
                    &srcBGRA, &lumaBuf, &matrix, 10000, nil, 5000, vImage_Flags(kvImageNoFlags)
                )
                guard matErr == kvImageNoError else { return nil }

                var scaleErr: vImage_Error = kvImageNoError
                let out = [UInt8](unsafeUninitializedCapacity: dstPixels) { buf, count in
                    var dst = vImage_Buffer(
                        data: buf.baseAddress,
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(width),
                        rowBytes: width
                    )
                    scaleErr = vImageScale_Planar8(
                        &lumaBuf, &dst, nil, vImage_Flags(kvImageHighQualityResampling)
                    )
                    count = (scaleErr == kvImageNoError) ? dstPixels : 0
                }
                return scaleErr == kvImageNoError ? out : nil
            }

            // Fast zero-copy path for contiguous/strided sRGB BGRA8888 images (including cropped CGImages).
            let rowBytes = cg.bytesPerRow
            let (rowBytesNeeded, rbOverflow) = srcW.multipliedReportingOverflow(by: 4)
            let (tailRows, tailOverflow) = (srcH - 1).multipliedReportingOverflow(by: rowBytes)
            let (minLen, minLenOverflow) = tailRows.addingReportingOverflow(rowBytesNeeded)
            if cg.bitsPerComponent == 8,
               cg.bitsPerPixel == 32,
               cg.decode == nil,
               cg.colorSpace?.name == CGColorSpace.sRGB,
               cg.byteOrderInfo == .order32Little,
               (cg.alphaInfo == .premultipliedFirst || cg.alphaInfo == .noneSkipFirst),
               !rbOverflow, !tailOverflow, !minLenOverflow,
               rowBytes >= rowBytesNeeded,
               let data = cg.dataProvider?.data,
               CFDataGetLength(data) >= minLen,
               let ptr = CFDataGetBytePtr(data) {
                if let out = withExtendedLifetime(data, {
                    var src = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: ptr),
                        height: vImagePixelCount(srcH),
                        width: vImagePixelCount(srcW),
                        rowBytes: rowBytes
                    )
                    return matrixAndScale(srcBGRA: &src)
                }) {
                    return out
                }
            }

            // General vImage sRGB BGRA8888 conversion path for other color spaces and pixel layouts.
            if let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
                let out: [UInt8]? = withExtendedLifetime(srgb) {
                    var format = vImage_CGImageFormat(
                        bitsPerComponent: 8,
                        bitsPerPixel: 32,
                        colorSpace: Unmanaged.passUnretained(srgb),
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                        version: 0,
                        decode: nil,
                        renderingIntent: .defaultIntent
                    )
                    var src = vImage_Buffer()
                    let initErr = vImageBuffer_InitWithCGImage(&src, &format, nil, cg, vImage_Flags(kvImageNoFlags))
                    defer {
                        if src.data != nil { free(src.data) }
                    }
                    guard initErr == kvImageNoError,
                          src.data != nil,
                          Int(src.width) == srcW,
                          Int(src.height) == srcH,
                          src.rowBytes >= srcW * 4 else {
                        return nil
                    }
                    return matrixAndScale(srcBGRA: &src)
                }
                if let out {
                    return out
                }
            }
        }

        // Fallback for < 4px images or if any vImage conversion fails.
        var bytes = [UInt8](repeating: 0, count: dstPixels)
        try bytes.withUnsafeMutableBytes { p in
            guard let c = CGContext(data: p.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { throw DiveError("无法核对画面。") }
            c.interpolationQuality = .medium
            c.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return bytes
    }
    func patch(_ point: CGPoint, in bounds: CGRect) -> [UInt8] {
        let x=(point.x-bounds.minX) * CGFloat(image.width) / bounds.width
        let y=(point.y-bounds.minY) * CGFloat(image.height) / bounds.height
        let rect=CGRect(x:x-44, y:y-24, width:88, height:48).integral
        guard let part=image.cropping(to: rect) else { return [] }
        return (try? Self.luma(part,width:88,height:48)) ?? []
    }
    /// Compare local structure rather than an entire screen of changing video.
    /// A translucent toolbar can change brightness under a stationary label.
    static func samePatch(_ a:[UInt8],_ b:[UInt8],strict:Bool) -> Bool {
        guard a.count == 88 * 48, a.count == b.count else { return false }
        return a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                guard let ba = pa.baseAddress, let bb = pb.baseAddress else { return false }
                return cpt_same_patch(ba, bb, pa.count, strict)
            }
        }
    }

    /// Computes remaining sleep duration (ms) for a non-conditional short `wait` anchored to screenshot
    /// capture time. Returns `0` immediately when the screen/control already changed during VLM RTT
    /// or when `elapsedSinceShotMs >= requestedMs`.
    static func remainingShortWaitMs(
        requestedMs: Int,
        elapsedSinceShotMs: Int,
        changedDuringRTT: Bool,
        minResidualMs: Int = 80
    ) -> Int {
        guard !changedDuringRTT, requestedMs > 0 else { return 0 }
        let elapsed = max(0, elapsedSinceShotMs)
        let residual = requestedMs - elapsed
        guard residual > 0 else { return 0 }
        let floorMs = min(max(0, minResidualMs), residual)
        return max(residual, floorMs)
    }

    /// Computes the fraction (`0.0...1.0`) of changed luma pixels (`absDiff > 20`, matching `Core.change`)
    /// inside a local ROI around `normalizedCenter` (Quartz top-left `0...1` coordinates).
    /// Zero allocations on `Picture.sample` (`320x200`); returns `0` on mismatched dimensions.
    static func localROIChange(
        before: [UInt8],
        after: [UInt8],
        normalizedCenter: CGPoint,
        sampleWidth: Int = Picture.sampleWidth,
        sampleHeight: Int = Picture.sampleHeight,
        halfW: Int = 18,
        halfH: Int = 12
    ) -> Double {
        guard sampleWidth > 0, sampleHeight > 0, halfW >= 0, halfH >= 0,
              normalizedCenter.x.isFinite, normalizedCenter.y.isFinite else {
            return 0
        }
        let (expected, overflow) = sampleWidth.multipliedReportingOverflow(by: sampleHeight)
        guard !overflow, expected > 0,
              before.count == expected, after.count == expected else {
            return 0
        }
        let nx = min(1.0, max(0.0, Double(normalizedCenter.x)))
        let ny = min(1.0, max(0.0, Double(normalizedCenter.y)))
        let cx = min(sampleWidth - 1, max(0, Int((nx * Double(sampleWidth - 1)).rounded())))
        let cy = min(sampleHeight - 1, max(0, Int((ny * Double(sampleHeight - 1)).rounded())))
        let x0 = max(0, cx - halfW)
        let x1 = min(sampleWidth - 1, cx + halfW)
        let y0 = max(0, cy - halfH)
        let y1 = min(sampleHeight - 1, cy + halfH)
        var changed = 0
        var total = 0
        before.withUnsafeBufferPointer { a in
            after.withUnsafeBufferPointer { b in
                for y in y0...y1 {
                    let row = y * sampleWidth
                    for x in x0...x1 {
                        let i = row + x
                        if abs(Int(a[i]) - Int(b[i])) > 20 {
                            changed += 1
                        }
                        total += 1
                    }
                }
            }
        }
        guard total > 0 else { return 0 }
        return Double(changed) / Double(total)
    }
}

struct Observation: Sendable {
    let pid: pid_t
    let bundle: String
    let name: String
    let windowID: CGWindowID
    let bounds: CGRect
    let ax: AXContext
    let picture: Picture
    let captured: Date
    var captureRoute:String="local"
    var limitedSharing=false
    var isDesktop=false
    var isIsolatedUnderlay=false
    var windowBounds:CGRect?
    var capturedTicks: UInt64 = DispatchTime.now().uptimeNanoseconds
    var effectiveWindowBounds:CGRect { windowBounds ?? ax.windowFrame ?? bounds }
    var hasStructure:Bool {WindowFrames.hasContent(picture.sample)}
    var contentControls:Int {ax.items.filter{!$0.windowControl}.count}
    var effectiveLimitedSharing: Bool {
        guard limitedSharing else { return false }
        if TurboPrivacyPolicy.isPrivacyEnforced { return true }
        return !hasStructure || picture.image.width < 16 || picture.image.height < 16
    }
    func requireVisualContent() throws {
        if effectiveLimitedSharing {
            throw DiveError("当前桌面未提供可共享的画面，只能使用本机控件和快捷键。未上传。")
        }
        guard hasStructure || contentControls>0 else {
            throw DiveError("系统只返回了空白画面，没有可核实的内容。未上传画面。")
        }
    }
    func withoutElementNumbers()->Self {
        let unnumbered=AXContext(windowTitle:ax.windowTitle,windowFrame:ax.windowFrame,items:[],
            focusedRole:ax.focusedRole,secure:ax.secure,focusedFrame:ax.focusedFrame,
            scrollAreas:ax.scrollAreas,focusedIsEmpty:ax.focusedIsEmpty,
            focusedIsEditable:ax.focusedIsEditable,
            textRegions:ax.textRegions,readouts:ax.readouts,
            axReadable:ax.axReadable,axTraversalComplete:ax.axTraversalComplete,
            axFocusQueryClean:ax.axFocusQueryClean,hasNonShellAXNode:ax.hasNonShellAXNode,
            focusedEditableAncestor:ax.focusedEditableAncestor,windowControlCount:ax.windowControlCount,
            hasModalOrSheet:ax.hasModalOrSheet,modalSignature:ax.modalSignature,
            nonWindowControlCount:ax.nonWindowControlCount,
            focusedIsSecureTextField:ax.focusedIsSecureTextField,
            focusedLabel:ax.focusedLabel,focusedSubrole:ax.focusedSubrole,
            focusedIdentifier:ax.focusedIdentifier,focusedInsideWebArea:ax.focusedInsideWebArea,
            focusedInToolbar:ax.focusedInToolbar,focusAncestryResolved:ax.focusAncestryResolved,
            webAreaFrame:ax.webAreaFrame)
        return Self(pid:pid,bundle:bundle,name:name,windowID:windowID,bounds:bounds,ax:unnumbered,
                    picture:picture,captured:captured,captureRoute:captureRoute,limitedSharing:limitedSharing,
                    isDesktop:isDesktop,isIsolatedUnderlay:isIsolatedUnderlay,windowBounds:windowBounds,
                    capturedTicks:capturedTicks)
    }
    func sameWindow(_ next:Self)->Bool {
        let allowSecure = !TurboPrivacyPolicy.isPrivacyEnforced || (!ax.secure && !next.ax.secure)
        if isDesktop && next.isDesktop {
            return allowSecure &&
                bounds.close(to:next.bounds,tolerance:1.0) &&
                picture.image.width==next.picture.image.width && picture.image.height==next.picture.image.height
        }
        return allowSecure && pid==next.pid && bundle==next.bundle &&
            windowID==next.windowID && bounds.close(to:next.bounds,tolerance:0.5) &&
            picture.image.width==next.picture.image.width && picture.image.height==next.picture.image.height
    }
    /// A coordinate on a visible card can remain stable when the nested
    /// web area is briefly absent from the accessibility tree.
    func stableLinkPoint(_ point:CGPoint,comparedTo next:Self)->Bool {
        guard !effectiveLimitedSharing, !next.effectiveLimitedSharing,
              sameWindow(next),
              ax.windowTitle==next.ax.windowTitle,bounds.contains(point),
              !ClickRequest.navigationArea(point,bounds:bounds) else {return false}
        let old=picture.patch(point,in:bounds),new=next.picture.patch(point,in:next.bounds)
        return WindowFrames.hasContent(old) && WindowFrames.hasContent(new) &&
            Picture.samePatch(old,new,strict:true)
    }
    /// Universal pixel-patch stability check for any visible control or input field
    /// (including top-of-page search bars and app header toolbars) when its AX node
    /// lazily hydrates or refines on hover.
    func stableControlPoint(_ point:CGPoint,comparedTo next:Self)->Bool {
        guard !effectiveLimitedSharing, !next.effectiveLimitedSharing,
              sameWindow(next),
              (isDesktop ? pid==next.pid : ax.windowTitle==next.ax.windowTitle),
              bounds.contains(point) else {return false}
        let old=picture.patch(point,in:bounds),new=next.picture.patch(point,in:next.bounds)
        return hasStructure && next.hasStructure &&
            Picture.samePatch(old,new,strict:true)
    }
    /// Resolve a snapshot-local number again after a new batch of results
    /// has been inserted. A stale number is never dispatched by itself.
    func rebound(_ action:Action,to next:Self,afterReview:Bool)->Action? {
        if matches(next,for:action,afterReview:afterReview) {return action}
        guard !afterReview,action.kind == .clickElement,let id=action.id,sameWindow(next),
              let old=ax.items.first(where:{$0.id==id}),old.canPress,!old.label.isEmpty else {return nil}
        let matches=next.ax.items.filter{old.label==$0.label && old.corresponds(to:$0)}
        guard matches.count==1,let item=matches.first else {return nil}
        var current=action
        current.id=item.id
        return current
    }
    func matches(_ next:Self,for action:Action,afterReview:Bool)->Bool {
        mismatch(next,for:action,afterReview:afterReview)==nil
    }

    /// Keep the reason separate from the whole-frame change statistic. A
    /// changing video outside a target must not veto an otherwise stable tap.
    enum Mismatch:String {case window, title, focus, element, patch, destination, review}
    func mismatch(_ next:Self,for action:Action,afterReview:Bool)->Mismatch? {
        guard sameWindow(next), effectiveLimitedSharing==next.effectiveLimitedSharing else {return .window}
        if !isDesktop {
            guard ax.windowTitle==next.ax.windowTitle else {return .title}
        } else if action.kind == .key || action.kind == .text || action.id != nil {
            guard pid==next.pid else {return .window}
        }
        if action.kind == .drag || action.kind == .stroke || action.kind == .follow {
            // Allow drag/stroke/follow destinations across dynamic preview canvases as long as
            // the target window itself has not changed.
            if afterReview, Core.change(picture.sample, next.picture.sample) >= 0.009 { return .review }
            return nil
        }
        if action.kind == .mouseUp {
            // Exempt in-place or dynamic-preview mouseUp from `.patch`/`.destination` mismatch so a
            // moving drag preview cannot strand the held button, while still enforcing window,
            // title, sharing, secure-input, and afterReview checks.
            if action.x != nil || action.y != nil {
                guard !next.effectiveLimitedSharing, (!TurboPrivacyPolicy.isPrivacyEnforced || !next.ax.secure) else { return .window }
                if isDesktop {
                    guard pid == next.pid else { return .window }
                }
            }
            if afterReview, Core.change(picture.sample, next.picture.sample) >= 0.009 { return .review }
            return nil
        }
        if action.kind == .key || action.kind == .text {
            guard ax.focusedRole == next.ax.focusedRole else {return .focus}
            switch (ax.focusedFrame,next.ax.focusedFrame) {
            case let (a?,b?) where a.close(to:b): break
            case (nil,nil): break
            default:return .focus
            }
        }
        if let id=action.id {
            guard let old=ax.items.first(where:{$0.id==id}),
                  let new=next.ax.items.first(where:{$0.id==id}),
                  old.corresponds(to:new) else {return .element}
        }
        func stable(_ point:CGPoint)->Bool {
            Picture.samePatch(picture.patch(point,in:bounds),
                              next.picture.patch(point,in:next.bounds),strict:afterReview)
        }
        if let point=try? action.target(in:self) {
            if action.id==nil && !stable(point) {return .patch}
            if let destination=action.to,!stable(destination.global(in:bounds)) {return .destination}
        }
        if afterReview,Core.change(picture.sample,next.picture.sample)>=0.009 {return .review}
        return nil
    }
    var modelContext: String {
        modelContext(coordinateSpace: .norm1000)
    }

    func modelContext(maxItems: Int) -> String {
        modelContext(coordinateSpace: .norm1000, opaqueInputHint: nil, maxItems: maxItems)
    }

    private static func berserkContextPriorityTier(for item: AXItem) -> Int {
        let hasLabel = !item.label.trimmed.isEmpty
        if item.isEditableInput {
            return hasLabel ? 0 : 1
        }
        let interactive = item.canPress || [
            "AXButton", "AXLink", "AXMenuItem", "AXTab", "AXCheckBox",
            "AXRadioButton", "AXSwitch", "AXPopUpButton", "AXMenuButton", "AXSegmentedControl"
        ].contains(item.role)
        if interactive {
            return hasLabel ? 2 : 3
        }
        return hasLabel ? 4 : 5
    }

    func modelContext(
        coordinateSpace: ProviderCapabilities.CoordinateSpace,
        opaqueInputHint: String? = nil,
        maxItems: Int? = nil
    ) -> String {
        let pw = picture.image.width
        let ph = picture.image.height
        let usePixels = coordinateSpace == .imagePixels && pw > 0 && ph > 0
        // Keep original IDs. A window's close button is not result number one.
        let nonWindowItems = ax.items.filter { !$0.windowControl }
        let selectedItems: [AXItem]
        if let maxItems {
            let cap = max(0, maxItems)
            if cap == 0 {
                selectedItems = []
            } else {
                selectedItems = nonWindowItems.enumerated()
                    .sorted { lhs, rhs in
                        let lt = Self.berserkContextPriorityTier(for: lhs.element)
                        let rt = Self.berserkContextPriorityTier(for: rhs.element)
                        return lt != rt ? lt < rt : lhs.offset < rhs.offset
                    }
                    .prefix(cap)
                    .map(\.element)
            }
        } else {
            selectedItems = nonWindowItems
        }
        let items = selectedItems.map { item -> String in
            if usePixels {
                let rx = Double(item.frame.center.x - bounds.minX) / Double(max(1, bounds.width))
                let ry = Double(item.frame.center.y - bounds.minY) / Double(max(1, bounds.height))
                let clampedX = min(1.0, max(0.0, rx.isFinite ? rx : 0.0))
                let clampedY = min(1.0, max(0.0, ry.isFinite ? ry : 0.0))
                let px = max(0, min(pw, Int((clampedX * Double(pw)).rounded())))
                let py = max(0, min(ph, Int((clampedY * Double(ph)).rounded())))
                return "#\(item.id) \(item.role) \(item.label) @\(px),\(py)"
            }
            let p=UnitPoint(item.frame.center, in:bounds)
            return "#\(item.id) \(item.role) \(item.label) @\(p.x),\(p.y)"
        }
        let scopePrefix: String
        if usePixels {
            scopePrefix = isDesktop
                ? "全桌面画面（\(pw)x\(ph) 像素坐标，x: 0..\(pw), y: 0..\(ph)），当前前台应用 \(name)"
                : "应用 \(name)（\(pw)x\(ph) 像素坐标，x: 0..\(pw), y: 0..\(ph)）"
        } else {
            scopePrefix = isDesktop ? "全桌面画面（0..1000 对应整块显示器），当前前台应用 \(name)" : "应用 \(name)"
        }
        let focusDescription: String = {
            let isOpaqueShellRole = ax.focusedRole.isEmpty ||
                ["AXWindow", "AXGroup", "AXUnknown", "AXApplication"].contains(ax.focusedRole)
            let isCleanOpaqueCanvas = isOpaqueShellRole &&
                (!TurboPrivacyPolicy.isPrivacyEnforced || !ax.secure) && !ax.focusedEditableAncestor &&
                ax.axReadable && ax.axTraversalComplete && ax.axFocusQueryClean &&
                contentControls == 0 && !ax.hasNonShellAXNode &&
                ax.scrollAreas.isEmpty && ax.textRegions.isEmpty && ax.readouts.isEmpty
            if isCleanOpaqueCanvas, let cleanHint = opaqueInputHint.flatMap({ $0.trimmed.isEmpty ? nil : $0 }) {
                return cleanHint
            }
            let isEditableInputFocus = TextInputGate.isEditableFocus(in: self, secureEventInput: false)
                || ActionFeedback.isEditableTextTarget(in: ax)
                || TextInputGate.standardEditableRoles.contains(ax.focusedRole)
                || ax.focusedIsEditable == true
                || ax.focusedEditableAncestor
            let isPositiveNumericKeypadSurface = !isEditableInputFocus
                && ax.axReadable
                && ax.windowFrame != nil
                && !ax.secure && !ax.focusedIsSecureTextField
                && ax.focusedRole != kAXSecureTextFieldSubrole && ax.focusedSubrole != kAXSecureTextFieldSubrole
                && !ax.hasModalOrSheet && ax.focusedRole != "AXSheet"
                && !ax.focusedInsideWebArea && ax.webAreaFrame == nil && ax.focusedRole != "AXWebArea"
                && !ax.items.contains(where: { $0.role == "AXWebArea" })
                && !TextInputGate.nonEditableContainerRoles.contains(ax.focusedRole) && ax.focusedRole != "AXCell"
                && (bundle.trimmed.lowercased() == "com.apple.calculator" || TextInputGate.hasPositiveNumericKeypad(in: self))
            if isPositiveNumericKeypadSurface {
                let rolePrefix = ax.focusedRole.isEmpty ? "数值键盘" : ax.focusedRole
                return "\(rolePrefix)（数值计算界面已就绪：无需输入框焦点，请直接一步调用 text(\"12*34=\") 键入完整 ASCII 算式，不要逐个点击数字键；若屏幕已有非零旧算式先 key([\"ESC\"]) 清零；仅用户明确要求逐个点击时才 click 按键）"
            }
            if isCleanOpaqueCanvas {
                return "无系统控件焦点信息（自绘窗口，本机无法读取内部焦点；若未聚焦请先 click 目标输入框一次）"
            }
            if isOpaqueShellRole {
                return ax.focusedRole
            }
            guard ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(ax.focusedRole) else {
                return ax.focusedRole
            }
            if ax.focusedIsEmpty == true {
                return "\(ax.focusedRole)（当前输入框已聚焦且实际为空，框内可见文字仅为热搜/占位提示 placeholder，无法被选中或删除，请直接调用 text 输入，严禁按 CMD+A 或 BACKSPACE）"
            }
            return "\(ax.focusedRole)（当前输入框已聚焦就绪，需要输入时请直接调用 text，无需再次点击输入框；若框内是灰色占位提示词同样不可删除，直接 text 输入）"
        }()
        return "\(scopePrefix)，窗口 \(ax.windowTitle)，焦点 \(focusDescription)\n" + items.joined(separator:"\n")
    }
}

/// Counts consecutive stale observations before input. A successful dispatch
/// starts a new step. Planning, waiting and inspection do not reset the count.
struct TargetRefreshBudget {
    private(set) var misses=0
    mutating func retry()->Bool {
        misses+=1
        return misses<5
    }
    mutating func dispatched(_ action:Action) {
        if action.effect {misses=0}
    }
    mutating func reset() {
        misses=0
    }
}

struct ProgressCarryover: Codable, Equatable, Sendable {
    struct Spot: Codable, Equatable, Sendable {
        let pid: pid_t
        let window: CGWindowID
        let point: CGPoint
        let unit: UnitPoint
        let hitFrame: CGRect?
        let riskLevel: RiskLevel
        let isHighRiskOrToggle: Bool
        let role: String
        let label: String
        let recordedStateRevision: Int
        let triggerPoint: CGPoint?
        var actualClicks: Int
        var failedAfterNonClickContextCount: Int
        var priorTurnClicks: Int = 0

        private enum CodingKeys: String, CodingKey {
            case pid, window, point, unit, hitFrame, riskLevel, isHighRiskOrToggle
            case role, label, recordedStateRevision, triggerPoint
            case actualClicks, failedAfterNonClickContextCount, priorTurnClicks
        }

        init(
            pid: pid_t,
            window: CGWindowID,
            point: CGPoint,
            unit: UnitPoint,
            hitFrame: CGRect?,
            riskLevel: RiskLevel,
            isHighRiskOrToggle: Bool,
            role: String,
            label: String,
            recordedStateRevision: Int,
            triggerPoint: CGPoint?,
            actualClicks: Int,
            failedAfterNonClickContextCount: Int,
            priorTurnClicks: Int = 0
        ) {
            self.pid = pid
            self.window = window
            self.point = point
            self.unit = unit
            self.hitFrame = hitFrame
            self.riskLevel = riskLevel
            self.isHighRiskOrToggle = isHighRiskOrToggle
            self.role = role
            self.label = label
            self.recordedStateRevision = recordedStateRevision
            self.triggerPoint = triggerPoint
            self.actualClicks = actualClicks
            self.failedAfterNonClickContextCount = failedAfterNonClickContextCount
            self.priorTurnClicks = priorTurnClicks
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            pid = try c.decode(pid_t.self, forKey: .pid)
            window = try c.decode(CGWindowID.self, forKey: .window)
            point = try c.decode(CGPoint.self, forKey: .point)
            unit = try c.decode(UnitPoint.self, forKey: .unit)
            hitFrame = try c.decodeIfPresent(CGRect.self, forKey: .hitFrame)
            riskLevel = try c.decode(RiskLevel.self, forKey: .riskLevel)
            isHighRiskOrToggle = try c.decode(Bool.self, forKey: .isHighRiskOrToggle)
            role = try c.decode(String.self, forKey: .role)
            label = try c.decode(String.self, forKey: .label)
            recordedStateRevision = try c.decode(Int.self, forKey: .recordedStateRevision)
            triggerPoint = try c.decodeIfPresent(CGPoint.self, forKey: .triggerPoint)
            actualClicks = try c.decode(Int.self, forKey: .actualClicks)
            failedAfterNonClickContextCount = try c.decode(Int.self, forKey: .failedAfterNonClickContextCount)
            priorTurnClicks = try c.decodeIfPresent(Int.self, forKey: .priorTurnClicks) ?? 0
        }
    }

    struct Pair: Codable, Equatable, Sendable {
        let pid: pid_t
        let window: CGWindowID
        let triggerPoint: CGPoint
        let stagnantPoint: CGPoint
    }

    struct LockedPoint: Codable, Equatable, Sendable {
        let pid: pid_t
        let window: CGWindowID
        let point: CGPoint
        let lockedAtRevision: Int?
        var hitFrame: CGRect? = nil
        var role: String = ""
        var lockedAXDigest: Int? = nil
        var lockedControlCount: Int? = nil
        var lockedFocusRole: String? = nil
        var lockedModalSignature: String? = nil
        var isProbationRelocked: Bool = false

        private enum CodingKeys: String, CodingKey {
            case pid, window, point, lockedAtRevision, hitFrame, role
            case lockedAXDigest, lockedControlCount, lockedFocusRole, lockedModalSignature
            case isProbationRelocked
        }

        init(
            pid: pid_t,
            window: CGWindowID,
            point: CGPoint,
            lockedAtRevision: Int?,
            hitFrame: CGRect? = nil,
            role: String = "",
            lockedAXDigest: Int? = nil,
            lockedControlCount: Int? = nil,
            lockedFocusRole: String? = nil,
            lockedModalSignature: String? = nil,
            isProbationRelocked: Bool = false
        ) {
            self.pid = pid
            self.window = window
            self.point = point
            self.lockedAtRevision = lockedAtRevision
            self.hitFrame = hitFrame
            self.role = role
            self.lockedAXDigest = lockedAXDigest
            self.lockedControlCount = lockedControlCount
            self.lockedFocusRole = lockedFocusRole
            self.lockedModalSignature = lockedModalSignature
            self.isProbationRelocked = isProbationRelocked
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            pid = try c.decode(pid_t.self, forKey: .pid)
            window = try c.decode(CGWindowID.self, forKey: .window)
            point = try c.decode(CGPoint.self, forKey: .point)
            lockedAtRevision = try c.decodeIfPresent(Int.self, forKey: .lockedAtRevision)
            hitFrame = try c.decodeIfPresent(CGRect.self, forKey: .hitFrame)
            role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
            lockedAXDigest = try c.decodeIfPresent(Int.self, forKey: .lockedAXDigest)
            lockedControlCount = try c.decodeIfPresent(Int.self, forKey: .lockedControlCount)
            lockedFocusRole = try c.decodeIfPresent(String.self, forKey: .lockedFocusRole)
            lockedModalSignature = try c.decodeIfPresent(String.self, forKey: .lockedModalSignature)
            isProbationRelocked = try c.decodeIfPresent(Bool.self, forKey: .isProbationRelocked) ?? false
        }
    }

    struct ProbationaryReleasedSpot: Codable, Equatable, Sendable {
        let x: CGFloat
        let y: CGFloat
        let pid: pid_t
        let windowID: CGWindowID
        var role: String = ""
        var hitFrame: CGRect? = nil

        var point: CGPoint { CGPoint(x: x, y: y) }

        private enum CodingKeys: String, CodingKey {
            case x, y, pid, windowID, role, hitFrame
        }

        init(
            x: CGFloat,
            y: CGFloat,
            pid: pid_t,
            windowID: CGWindowID,
            role: String = "",
            hitFrame: CGRect? = nil
        ) {
            self.x = x
            self.y = y
            self.pid = pid
            self.windowID = windowID
            self.role = role
            self.hitFrame = hitFrame
        }

        init(
            point: CGPoint,
            pid: pid_t,
            windowID: CGWindowID,
            role: String = "",
            hitFrame: CGRect? = nil
        ) {
            self.x = point.x
            self.y = point.y
            self.pid = pid
            self.windowID = windowID
            self.role = role
            self.hitFrame = hitFrame
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            x = try c.decode(CGFloat.self, forKey: .x)
            y = try c.decode(CGFloat.self, forKey: .y)
            pid = try c.decode(pid_t.self, forKey: .pid)
            windowID = try c.decode(CGWindowID.self, forKey: .windowID)
            role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
            hitFrame = try c.decodeIfPresent(CGRect.self, forKey: .hitFrame)
        }
    }

    var interactionStateRevision: Int = 0
    var stagnantClicks: [Spot] = []
    var protectedStagnantClicks: [Spot] = []
    var pingPongPairs: [Pair] = []
    var pingPongLockedPoints: [LockedPoint] = []
    var probationaryReleasedSpots: [ProbationaryReleasedSpot] = []

    private enum CodingKeys: String, CodingKey {
        case interactionStateRevision
        case stagnantClicks
        case protectedStagnantClicks
        case pingPongPairs
        case pingPongLockedPoints
        case probationaryReleasedSpots
    }

    init(
        interactionStateRevision: Int = 0,
        stagnantClicks: [Spot] = [],
        protectedStagnantClicks: [Spot] = [],
        pingPongPairs: [Pair] = [],
        pingPongLockedPoints: [LockedPoint] = [],
        probationaryReleasedSpots: [ProbationaryReleasedSpot] = []
    ) {
        self.interactionStateRevision = interactionStateRevision
        self.stagnantClicks = stagnantClicks
        self.protectedStagnantClicks = protectedStagnantClicks
        self.pingPongPairs = pingPongPairs
        self.pingPongLockedPoints = pingPongLockedPoints
        self.probationaryReleasedSpots = probationaryReleasedSpots
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        interactionStateRevision = try c.decodeIfPresent(Int.self, forKey: .interactionStateRevision) ?? 0
        stagnantClicks = try c.decodeIfPresent([Spot].self, forKey: .stagnantClicks) ?? []
        protectedStagnantClicks = try c.decodeIfPresent([Spot].self, forKey: .protectedStagnantClicks) ?? []
        pingPongPairs = try c.decodeIfPresent([Pair].self, forKey: .pingPongPairs) ?? []
        pingPongLockedPoints = try c.decodeIfPresent([LockedPoint].self, forKey: .pingPongLockedPoints) ?? []
        probationaryReleasedSpots = try c.decodeIfPresent([ProbationaryReleasedSpot].self, forKey: .probationaryReleasedSpots) ?? []
    }

    var isEmpty: Bool {
        stagnantClicks.isEmpty && protectedStagnantClicks.isEmpty &&
            pingPongPairs.isEmpty && pingPongLockedPoints.isEmpty &&
            probationaryReleasedSpots.isEmpty
    }

    /// Clears transient cycle and low-risk dead-point locks for a fresh user turn while
    /// preserving `protectedStagnantClicks` (send/submit/pay/delete/toggle protection)
    /// and capturing released low-risk points into `probationaryReleasedSpots`.
    func clearingTransientLocksForFreshUserTurn(
        retainProbationary: Bool = true,
        releaseProbationRelocked: Bool = false
    ) -> ProgressCarryover {
        let preservedProtected = protectedStagnantClicks.map { s in
            Spot(
                pid: s.pid,
                window: s.window,
                point: s.point,
                unit: s.unit,
                hitFrame: s.hitFrame,
                riskLevel: s.riskLevel,
                isHighRiskOrToggle: s.isHighRiskOrToggle,
                role: s.role,
                label: s.label,
                recordedStateRevision: s.recordedStateRevision,
                triggerPoint: s.triggerPoint,
                actualClicks: 0,
                failedAfterNonClickContextCount: s.failedAfterNonClickContextCount,
                priorTurnClicks: s.priorTurnClicks + s.actualClicks
            )
        }

        let preservedRelocked = pingPongLockedPoints.filter {
            $0.isProbationRelocked && !releaseProbationRelocked
        }

        func isProtectedSpot(point: CGPoint, pid: pid_t, window: CGWindowID) -> Bool {
            preservedProtected.contains { s in
                guard s.pid == pid && s.window == window else { return false }
                if hypot(s.point.x - point.x, s.point.y - point.y) <= 15 { return true }
                if let rect = s.hitFrame, !rect.isEmpty, rect.contains(point) { return true }
                return false
            }
        }

        func isPreservedRelocked(point: CGPoint, pid: pid_t, window: CGWindowID, role: String = "", hitFrame: CGRect? = nil) -> Bool {
            preservedRelocked.contains { locked in
                guard locked.pid == pid && locked.window == window else { return false }
                if hypot(locked.point.x - point.x, locked.point.y - point.y) <= 15 { return true }
                if ProgressGuard.matchesCompactControlFrame(role: locked.role, hitFrame: locked.hitFrame, at: point) {
                    return true
                }
                if ProgressGuard.matchesCompactControlFrame(role: role, hitFrame: hitFrame, at: locked.point) {
                    return true
                }
                return false
            }
        }

        var nextProbationary: [ProbationaryReleasedSpot] = []
        if retainProbationary {
            func appendProbationary(
                point: CGPoint,
                pid: pid_t,
                window: CGWindowID,
                role: String = "",
                hitFrame: CGRect? = nil
            ) {
                guard point.x.isFinite, point.y.isFinite else { return }
                guard !isProtectedSpot(point: point, pid: pid, window: window) else { return }
                guard !isPreservedRelocked(point: point, pid: pid, window: window, role: role, hitFrame: hitFrame) else { return }
                if let existingIdx = nextProbationary.firstIndex(where: {
                    $0.pid == pid && $0.windowID == window &&
                    (hypot($0.x - point.x, $0.y - point.y) <= 15 ||
                     ProgressGuard.matchesCompactControlFrame(role: $0.role, hitFrame: $0.hitFrame, at: point) ||
                     ProgressGuard.matchesCompactControlFrame(role: role, hitFrame: hitFrame, at: $0.point))
                }) {
                    if nextProbationary[existingIdx].role.isEmpty && !role.isEmpty {
                        nextProbationary[existingIdx].role = role
                    }
                    if nextProbationary[existingIdx].hitFrame == nil, let hitFrame {
                        nextProbationary[existingIdx].hitFrame = hitFrame
                    }
                } else {
                    nextProbationary.append(ProbationaryReleasedSpot(
                        point: point,
                        pid: pid,
                        windowID: window,
                        role: role,
                        hitFrame: hitFrame
                    ))
                }
            }

            for spot in probationaryReleasedSpots {
                appendProbationary(
                    point: spot.point,
                    pid: spot.pid,
                    window: spot.windowID,
                    role: spot.role,
                    hitFrame: spot.hitFrame
                )
            }
            for locked in pingPongLockedPoints where !(locked.isProbationRelocked && !releaseProbationRelocked) {
                appendProbationary(
                    point: locked.point,
                    pid: locked.pid,
                    window: locked.window,
                    role: locked.role,
                    hitFrame: locked.hitFrame
                )
            }
            for spot in stagnantClicks where !spot.isHighRiskOrToggle && spot.riskLevel != .high {
                appendProbationary(
                    point: spot.point,
                    pid: spot.pid,
                    window: spot.window,
                    role: spot.role,
                    hitFrame: spot.hitFrame
                )
            }
            for pair in pingPongPairs {
                appendProbationary(point: pair.stagnantPoint, pid: pair.pid, window: pair.window)
            }
            if nextProbationary.count > 24 {
                nextProbationary.removeFirst(nextProbationary.count - 24)
            }
        }

        return ProgressCarryover(
            interactionStateRevision: interactionStateRevision,
            stagnantClicks: [],
            protectedStagnantClicks: preservedProtected,
            pingPongPairs: [],
            pingPongLockedPoints: preservedRelocked,
            probationaryReleasedSpots: nextProbationary
        )
    }
}

typealias ProbationaryReleasedSpot = ProgressCarryover.ProbationaryReleasedSpot

struct ProgressGuard {
    private static let repeatableEditChords: Set<String> = [
        "LEFT", "RIGHT", "UP", "DOWN", "SPACE",
        "CMD+B", "CMD+Z", "CMD+SHIFT+Z", "CMD+=", "CMD+-"
    ]
    private static func isRepeatableEditShortcut(_ action: Action) -> Bool {
        guard action.kind == .key, let keys = action.keys, !keys.isEmpty else { return false }
        var normalized = keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
        if normalized.count >= 2 {
            let modCount = normalized.count - 1
            let isMod: (String) -> Bool = { ["CMD", "CTRL", "ALT", "SHIFT"].contains($0) }
            if normalized[..<modCount].allSatisfy(isMod) && !isMod(normalized[modCount]) {
                let order: [String: Int] = ["CMD": 0, "CTRL": 1, "ALT": 2, "SHIFT": 3]
                let sortedMods = normalized[..<modCount].sorted { (order[$0] ?? 4) < (order[$1] ?? 4) }
                normalized = Array(sortedMods) + [normalized[modCount]]
            }
        }
        return repeatableEditChords.contains(normalized.joined(separator: "+"))
    }
    enum BlockedRepeatVerdict: Equatable, Sendable {
        case firstIntercept(actualClicks: Int, blockedRepeats: Int)
        case repeatedIntercept(actualClicks: Int, blockedRepeats: Int)
        case pingPongDetected(actualClicks: Int, blockedRepeats: Int)
        case exhausted(actualClicks: Int, blockedRepeats: Int)
    }

    private struct StagnantSpot: Sendable {
        let pid: pid_t
        let window: CGWindowID
        let point: CGPoint
        let unit: UnitPoint
        let hitFrame: CGRect?
        let riskLevel: RiskLevel
        let isHighRiskOrToggle: Bool
        let role: String
        let label: String
        let recordedStateRevision: Int
        let triggerPoint: CGPoint?
        var actualClicks: Int
        var failedAfterNonClickContextCount: Int
        var priorTurnClicks: Int = 0
        var currentTurnClicks: Int = 0
    }
    private struct PingPongPair: Sendable {
        let pid: pid_t
        let window: CGWindowID
        let triggerPoint: CGPoint
        let stagnantPoint: CGPoint
    }
    private struct BlockedProposalEntry: Equatable, Sendable {
        let pid: pid_t
        let window: CGWindowID
        let point: CGPoint
        /// Non-nil for cycle locks (`lockOscillatingCycle`) that survive until a genuine
        /// `.substantive` step advances `interactionStateRevision > lockedAtRevision`.
        /// `nil` for permanent A<->B pair locks recorded by `recordBlockedRepeat`.
        var lockedAtRevision: Int? = nil
        var hitFrame: CGRect? = nil
        var role: String = ""
        var lockedAXDigest: Int? = nil
        var lockedControlCount: Int? = nil
        var lockedFocusRole: String? = nil
        var lockedModalSignature: String? = nil
        var isProbationRelocked: Bool = false
    }
    private struct CooldownSpotKey: Hashable, Sendable {
        let pid: pid_t
        let window: CGWindowID
        let qx: Int
        let qy: Int

        static let quantizationPt: CGFloat = 24.0

        init(pid: pid_t, window: CGWindowID, qx: Int, qy: Int) {
            self.pid = pid
            self.window = window
            self.qx = qx
            self.qy = qy
        }

        init(pid: pid_t, window: CGWindowID, point: CGPoint) {
            self.pid = pid
            self.window = window
            self.qx = Int((point.x / Self.quantizationPt).rounded())
            self.qy = Int((point.y / Self.quantizationPt).rounded())
        }
    }
    private static let maxStagnantSpots = 6
    private static let maxConsecutiveSameRun = 12
    private static func hitLabel(for action: Action, in frame: Observation, explicitLabel: String = "") -> String {
        if !explicitLabel.trimmed.isEmpty { return explicitLabel.trimmed }
        guard [.click, .clickElement].contains(action.kind) else { return "" }
        if let id = action.id {
            return frame.ax.items.first(where: { $0.id == id })?.label ?? ""
        }
        guard let point = try? action.target(in: frame) else { return "" }
        let hits = frame.ax.items.filter { $0.frame.contains(point) && !$0.label.trimmed.isEmpty }
        return hits.min(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })?.label ?? ""
    }
    private static func hitRole(for action: Action, in frame: Observation, explicitRole: String = "") -> String {
        if !explicitRole.trimmed.isEmpty { return explicitRole.trimmed }
        guard [.click, .clickElement].contains(action.kind) else { return "" }
        if let id = action.id {
            return frame.ax.items.first(where: { $0.id == id })?.role ?? ""
        }
        guard let point = try? action.target(in: frame) else { return "" }
        let hits = frame.ax.items.filter { $0.frame.contains(point) }
        return hits.min(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })?.role ?? ""
    }
    private static func isDeleteOrSendingClick(_ action: Action, in frame: Observation, explicitLabel: String = "") -> Bool {
        guard [.click, .clickElement].contains(action.kind) else { return false }
        let label = hitLabel(for: action, in: frame, explicitLabel: explicitLabel)
        if DestructiveGuard.isItemDeleteAction(action, focusedRole: frame.ax.focusedRole, targetLabel: label) {
            return true
        }
        let lower = label.trimmed.lowercased()
        guard !lower.isEmpty, lower.count <= 40 else { return false }
        let sendTerms = [
            "发送", "send", "提交", "发布", "回复", "submit", "publish",
            "支付", "付款", "结算", "下单", "确认订单", "pay", "checkout", "place order", "purchase"
        ]
        return sendTerms.contains(where: lower.contains)
    }
    private static func isToggleOrProtectedControl(role: String, label: String) -> Bool {
        if ["AXSwitch", "AXCheckBox"].contains(role) { return true }
        let lower = label.trimmed.lowercased()
        guard !lower.isEmpty, lower.count <= 40 else { return false }
        let toggleTerms = ["播放", "暂停", "静音", "取消静音", "play", "pause", "mute", "unmute", "toggle"]
        return toggleTerms.contains(where: lower.contains)
    }
    struct ConditionalWaitBudget: Equatable, Sendable {
        var maxPolls: Int = 15
        var maxWallSeconds: Double = 60.0
        var polls: Int = 0
        var startedAt: ContinuousClock.Instant? = nil

        mutating func recordPoll(now: ContinuousClock.Instant = .now) -> String? {
            if startedAt == nil {
                startedAt = now
            }
            polls += 1
            let elapsedSeconds = elapsed(at: now)
            if polls > maxPolls || elapsedSeconds > maxWallSeconds {
                let elapsedSec = max(1, Int(elapsedSeconds.rounded()))
                return "已持续等待观察 \(polls - 1) 次（约 \(elapsedSec) 秒），目标条件仍未出现，已暂停等待。请告知是否继续或更换操作。"
            }
            return nil
        }

        func elapsed(at now: ContinuousClock.Instant = .now) -> Double {
            guard let startedAt else { return 0 }
            let d = startedAt.duration(to: now)
            return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        }

        mutating func reset() {
            polls = 0
            startedAt = nil
        }
    }

    static func isCompoundConditionalGoal(_ goal: String) -> Bool {
        let trimmed = goal.trimmed
        guard trimmed.count >= 4 else { return false }
        let lower = trimmed.lowercased()

        // Explicit Chinese "直到..." monitoring loop
        if trimmed.contains("直到") {
            return true
        }

        let visualStateTriggers = [
            "出现", "变成", "变为", "变绿", "变红", "变蓝", "变亮", "变暗", "变黑", "变白",
            "显示", "弹出", "跳出", "好了", "亮起", "消失", "完成", "结束", "出来",
            "刷出", "加载", "下载", "导出", "渲染", "编译", "安装", "到达",
            "倒计时", "进度", "画面", "屏幕", "看到"
        ]
        let actionTriggers = [
            "暂停", "点击", "点", "按", "停止", "停", "关闭", "关", "打开",
            "开", "截屏", "截图", "告诉", "提醒", "继续", "发送", "保存", "运行", "提交", "切换"
        ]

        // "等到..." / "一直等..." / "等...完成后/完后/完再/好了/结束/出现..."
        if trimmed.contains("等到") || trimmed.contains("一直等") {
            return true
        }
        if trimmed.contains("等") {
            let waitCompletions = [
                "完成后", "完后", "完再", "完就", "好了", "好后", "好再",
                "结束", "出现", "出来", "变绿", "变红", "变蓝", "变亮", "变暗", "变黑", "变白",
                "弹出", "跳出", "亮起", "消失",
                "加载完", "下载完", "导出完", "渲染完", "编译完", "运行完", "安装完"
            ]
            if waitCompletions.contains(where: trimmed.contains) {
                return true
            }
        }

        // "...的时候..." paired with visual/state trigger (e.g. "画面出现399的时候帮我点暂停")
        if trimmed.contains("的时候") && visualStateTriggers.contains(where: trimmed.contains) {
            return true
        }

        // "当...出现/完成/...时/后/再/就"
        if trimmed.contains("当") &&
            visualStateTriggers.contains(where: trimmed.contains) &&
            ["时", "后", "再", "就"].contains(where: trimmed.contains) {
            return true
        }

        // "一旦/只要" + visual/state trigger
        if (trimmed.contains("一旦") || trimmed.contains("只要")) &&
            visualStateTriggers.contains(where: trimmed.contains) {
            return true
        }

        // "如果/要是/假如/倘若" + visual/state trigger + consequent cue/action
        if ["如果", "要是", "假如", "倘若"].contains(where: trimmed.contains) &&
            visualStateTriggers.contains(where: trimmed.contains) &&
            (actionTriggers.contains(where: trimmed.contains) || ["就", "再", "便", "立刻", "马上", "直接"].contains(where: trimmed.contains)) {
            return true
        }

        // Direct completion/appearance + follow-up action ("下载完成后打开", "出现399时点暂停", "出现399就暂停")
        let completionMarkers = ["完成后", "下载完后", "加载完后", "导出完后", "渲染完后", "编译完后", "结束后", "倒计时结束"]
        if completionMarkers.contains(where: trimmed.contains) && actionTriggers.contains(where: trimmed.contains) {
            return true
        }
        if ["出现", "看到", "显示", "变成", "变为", "变绿", "变红", "变蓝", "变亮", "变暗", "变黑", "变白", "弹出", "跳出", "好了", "亮起", "消失"].contains(where: trimmed.contains) &&
            ["时", "的时候", "之后", "以后", "就", "再"].contains(where: trimmed.contains) &&
            actionTriggers.contains(where: trimmed.contains) {
            return true
        }

        // English conditional monitoring goals
        let enStateWords = ["appears", "appear", "shows", "finishes", "finish", "finished", "completes", "complete", "completed", "done", "reaches", "turns", "changes", "loads", "ready", "ends"]
        let enActionWords = ["click", "pause", "stop", "open", "press", "tap", "close", "tell", "notify", "then"]
        if (lower.contains("wait until") || lower.contains("wait for") || lower.contains("until ")) &&
            enStateWords.contains(where: lower.contains) {
            return true
        }
        if (lower.contains("when ") || lower.contains("once ") || lower.contains("as soon as ")) &&
            enStateWords.contains(where: lower.contains) &&
            enActionWords.contains(where: lower.contains) {
            return true
        }
        return false
    }

    private struct ToggleClickSpot: Sendable {
        let pid: pid_t
        let window: CGWindowID
        let point: CGPoint
        var count: Int
    }

    static func toggleRepeatWarningMessage(forRole role: String? = nil) -> String {
        if let role, ["AXComboBox", "AXPopUpButton", "AXMenuButton"].contains(role) {
            return "【状态核对提醒】你刚刚已点击过该下拉选择控件（\(role)）一次；重复点击同一位置可能会把已展开的选项面板重新收起！请先核对当前画面：若选项列表已展开，请直接点击目标选项文字正中，或使用 key [\"DOWN\"] + [\"RETURN\"] 选择，不要盲目重复点击触发框。"
        }
        return "【状态核对提醒】你刚刚已点击过该坐标一次；若该按钮是播放/暂停或开关控件，重复点击会反向切换状态。请先核对当前画面：若已在播放且正在等待条件，请使用 wait(wait_mode=\"condition\") 观察，不要重复点击同一按钮。"
    }

    private static func isCalculatorApp(_ frame: Observation) -> Bool {
        let bundleLower = frame.bundle.trimmed.lowercased()
        let nameLower = frame.name.trimmed.lowercased()
        let titleLower = frame.ax.windowTitle.trimmed.lowercased()
        return bundleLower.contains("calculator") ||
            nameLower.contains("calculator") || frame.name.contains("计算器") ||
            titleLower.contains("calculator") || frame.ax.windowTitle.contains("计算器")
    }

    private static func isRepeatableClickExclusion(role: String, label: String) -> Bool {
        if ["AXIncrementor", "AXStepper"].contains(role) {
            return true
        }
        let trimmed = label.trimmed
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()

        // Calculator digits / arithmetic / clear keys (exact or pure-symbol match to avoid false positives)
        let exactNumericAndCalc: Set<String> = [
            "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
            "+", "-", "−", "×", "÷", "*", "/", "=", ".", "%", "±", "+/-",
            "c", "ac", "ce", "清除", "退格", "clear", "all clear", "backspace",
            "<", ">", "‹", "›", "«", "»", "←", "→", "↑", "↓", "▲", "▼", "◀", "▶"
        ]
        if exactNumericAndCalc.contains(lower) {
            return true
        }
        let arithChars = CharacterSet(charactersIn: "0123456789+-−×÷*/=.%± ")
        if trimmed.unicodeScalars.allSatisfy({ arithChars.contains($0) }) {
            return true
        }

        // Stepper / zoom / pagination / scroll / volume / undo-redo Chinese terms
        let cnRepeatableTerms = [
            "加", "减", "放大", "缩小", "上一页", "下一页", "下一步", "上一步",
            "增加", "减少", "点赞", "撤销", "重做", "清除", "退格",
            "音量", "调大", "调小", "快进", "快退", "上翻", "下翻"
        ]
        if cnRepeatableTerms.contains(where: trimmed.contains) {
            return true
        }

        // English repeatable controls (matched on ASCII word boundaries to avoid substring collisions like "playback")
        let asciiWords = Set(
            lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        )
        let enRepeatableWords: Set<String> = [
            "next", "prev", "previous", "plus", "minus", "increment", "decrement",
            "undo", "redo", "axincrementor", "axstepper", "upvote", "like", "volume"
        ]
        if !asciiWords.isDisjoint(with: enRepeatableWords) {
            return true
        }
        if lower.contains("zoom in") || lower.contains("zoom out") ||
            lower.contains("page up") || lower.contains("page down") {
            return true
        }
        return false
    }

    private static func goalRequestsExplicitMultiClick(_ goal: String) -> Bool {
        let lower = goal.trimmed.lowercased()
        guard !lower.isEmpty else { return false }
        let phrases = [
            "连点", "点两次", "多点几下", "点击2次", "点击两次",
            "连击", "点两下", "点几下", "多点几次", "点击多次",
            "点三次", "点击3次", "点击三次",
            "click twice", "multiple times"
        ]
        return phrases.contains(where: lower.contains)
    }

    func wouldWarnToggleRepeat(
        for action: Action,
        in frame: Observation,
        goal: String,
        targetLabel: String = ""
    ) -> Bool {
        if Self.isRepeatableEditShortcut(action) { return false }
        guard [.click, .clickElement].contains(action.kind),
              let point = try? action.target(in: frame) else { return false }
        if Self.isCalculatorApp(frame) || Self.goalRequestsExplicitMultiClick(goal) {
            return false
        }
        let resolvedRole = Self.hitRole(for: action, in: frame)
        let resolvedLabel = Self.hitLabel(for: action, in: frame, explicitLabel: targetLabel)
        if Self.isRepeatableClickExclusion(role: resolvedRole, label: resolvedLabel) {
            return false
        }
        return recentToggleClickSpots.contains {
            $0.pid == frame.pid &&
            $0.window == frame.windowID &&
            $0.count >= 1 &&
            hypot($0.point.x - point.x, $0.point.y - point.y) <= 18
        }
    }

    mutating func toggleRepeatWarningIfNeeded(
        for action: Action,
        in frame: Observation,
        goal: String,
        targetLabel: String?
    ) -> String? {
        if Self.isRepeatableEditShortcut(action) { return nil }
        guard [.click, .clickElement].contains(action.kind),
              let point = try? action.target(in: frame) else { return nil }
        if Self.isCalculatorApp(frame) || Self.goalRequestsExplicitMultiClick(goal) {
            return nil
        }
        var resolvedRole = Self.hitRole(for: action, in: frame)
        if ["", "AXGroup", "AXWebArea", "AXScrollArea", "AXUnknown"].contains(resolvedRole),
           ["AXComboBox", "AXPopUpButton", "AXMenuButton"].contains(frame.ax.focusedRole),
           let fRect = frame.ax.focusedFrame,
           fRect.insetBy(dx: -4, dy: -4).contains(point) {
            resolvedRole = frame.ax.focusedRole
        }
        let resolvedLabel = Self.hitLabel(for: action, in: frame, explicitLabel: targetLabel ?? "")
        if Self.isRepeatableClickExclusion(role: resolvedRole, label: resolvedLabel) {
            return nil
        }
        if let idx = recentToggleClickSpots.firstIndex(where: {
            $0.pid == frame.pid &&
            $0.window == frame.windowID &&
            hypot($0.point.x - point.x, $0.point.y - point.y) <= 18
        }) {
            recentToggleClickSpots[idx].count += 1
            return recentToggleClickSpots[idx].count == 2 ? Self.toggleRepeatWarningMessage(forRole: resolvedRole) : nil
        }
        recentToggleClickSpots.append(ToggleClickSpot(pid: frame.pid, window: frame.windowID, point: point, count: 1))
        if recentToggleClickSpots.count > 12 {
            recentToggleClickSpots.removeFirst(recentToggleClickSpots.count - 12)
        }
        return nil
    }

    private var previous: Action?
    private var previousPID: pid_t?
    private var previousWasConditionalWait = false
    private var same = 0
    private var consecutiveSameRun = 0
    private(set) var ineffective = 0
    private(set) var actualClickCount = 0
    private(set) var blockedRepeatCount = 0
    private(set) var consecutiveBlockedRepeats = 0
    private(set) var interactionStateRevision = 0 {
        didSet {
            if interactionStateRevision != oldValue {
                exemptedCooldownSpots.removeAll()
            }
        }
    }
    var conditionalWaitBudget = ConditionalWaitBudget()
    var conditionalWaitPolls: Int { conditionalWaitBudget.polls }
    var conditionalWaitStartedAt: ContinuousClock.Instant? { conditionalWaitBudget.startedAt }
    private var pendingConditionalWaitPollFromBefore = false
    private var recentToggleClickSpots: [ToggleClickSpot] = []
    private var lastPoint: CGPoint?
    private var lastEndPoint: CGPoint?
    private var lastEffectiveInteractionPoint: (pid: pid_t, window: CGWindowID, point: CGPoint)?
    private(set) var lastClickWasCooldownTransient: Bool = false
    private(set) var lastStepExemptedCooldown: Bool = false
    private var exemptedCooldownSpots: [CooldownSpotKey: CGPoint] = [:]
    private var lastAdvanceWasNonClick = false
    private var lastBlockedPoint: (pid: pid_t, window: CGWindowID, point: CGPoint)?
    private struct WindowBucketKey: Hashable, Sendable {
        let pid: pid_t
        let window: CGWindowID
    }
    private struct CompactFocusSnapshot: Equatable, Sendable {
        let role: String
        let frame: CGRect
    }
    private struct WindowFocusRing: Sendable {
        var windowTitle: String
        var entries: [CompactFocusSnapshot] = []
    }
    private static let maxCompactFocusPerWindow = 4
    private static let maxCompactFocusWindows = 16

    private var stagnantClicks: [StagnantSpot] = []
    private var protectedStagnantClicks: [StagnantSpot] = []
    private var pingPongPairs: [PingPongPair] = []
    private var recentBlockedProposals: [BlockedProposalEntry] = []
    private var pingPongLockedPoints: [BlockedProposalEntry] = []
    private(set) var probationaryReleasedSpots: [ProgressCarryover.ProbationaryReleasedSpot] = []
    private var recentCompactFocusRings: [WindowBucketKey: WindowFocusRing] = [:]
    private var recentCompactFocusWindowOrder: [WindowBucketKey] = []

    func hasExemptedCooldownSpot(at point: CGPoint, in frame: Observation) -> Bool {
        guard point.x.isFinite, point.y.isFinite else { return false }
        let key = CooldownSpotKey(pid: frame.pid, window: frame.windowID, point: point)
        if exemptedCooldownSpots[key] != nil {
            return true
        }
        for dx in -1...1 {
            for dy in -1...1 {
                if dx == 0 && dy == 0 { continue }
                let neighbor = CooldownSpotKey(pid: frame.pid, window: frame.windowID, qx: key.qx + dx, qy: key.qy + dy)
                if let prev = exemptedCooldownSpots[neighbor],
                   hypot(prev.x - point.x, prev.y - point.y) < CooldownSpotKey.quantizationPt {
                    return true
                }
            }
        }
        return false
    }

    private mutating func recordExemptedCooldownSpot(at point: CGPoint, in frame: Observation) {
        guard point.x.isFinite, point.y.isFinite else { return }
        if exemptedCooldownSpots.count >= 64 {
            exemptedCooldownSpots.removeAll()
        }
        let key = CooldownSpotKey(pid: frame.pid, window: frame.windowID, point: point)
        exemptedCooldownSpots[key] = point
    }

    mutating func reset() {
        self = Self()
    }

    mutating func resetForModelEscalation() {
        // A new planner gets a fresh budget. The last ineffective clicks still
        // belong to this window, regardless of which planner proposed them.
        ineffective = 0
        same = 0
        consecutiveSameRun = 0
        consecutiveBlockedRepeats = 0
        lastBlockedPoint = nil
        lastClickWasCooldownTransient = false
        lastStepExemptedCooldown = false
        exemptedCooldownSpots.removeAll()
    }

    private static let compactControlRoles: Set<String> = [
        "AXTextField", "AXSearchField", "AXComboBox", "AXButton", "AXTab", "AXTabButton"
    ]

    private static let wideTextFieldRoles: Set<String> = [
        "AXTextField", "AXSearchField"
    ]

    private static let tabControlRoles: Set<String> = [
        "AXTab", "AXTabButton"
    ]

    private static func isCompactControlRect(_ rect: CGRect, role: String) -> Bool {
        guard !rect.isEmpty,
              rect.width > 0, rect.height > 0,
              rect.width.isFinite, rect.height.isFinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite else { return false }
        if role == "AXComboBox" {
            return rect.width <= 160 && rect.height <= 80
        }
        if wideTextFieldRoles.contains(role) {
            return rect.width <= 480 && rect.height <= 120
        }
        if tabControlRoles.contains(role) {
            return rect.width <= 380 && rect.height <= 72
        }
        return rect.width <= 480 && rect.height <= 72
    }

    private static func isWideInputBarRect(_ rect: CGRect, role: String) -> Bool {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.width > 0, rect.height > 0 else { return false }
        if role == "AXComboBox" {
            return rect.width > 160 && rect.width <= 1600 && rect.height <= 80
        }
        if wideTextFieldRoles.contains(role) {
            return rect.width > 480 && rect.width <= 1600 && rect.height <= 120
        }
        return false
    }

    private static func isTrackableControlRect(_ rect: CGRect, role: String) -> Bool {
        isCompactControlRect(rect, role: role) || isWideInputBarRect(rect, role: role)
    }

    fileprivate static func matchesCompactControlFrame(role: String, hitFrame: CGRect?, at point: CGPoint) -> Bool {
        guard compactControlRoles.contains(role),
              let rect = hitFrame,
              isCompactControlRect(rect, role: role) else { return false }
        return rect.contains(point)
    }

    private mutating func recordCompactFocusSnapshot(from frame: Observation) {
        let key = WindowBucketKey(pid: frame.pid, window: frame.windowID)
        let title = frame.ax.windowTitle
        if var existing = recentCompactFocusRings[key], existing.windowTitle != title {
            existing = WindowFocusRing(windowTitle: title, entries: [])
            recentCompactFocusRings[key] = existing
        }
        guard Self.compactControlRoles.contains(frame.ax.focusedRole),
              let fRect = frame.ax.focusedFrame,
              Self.isTrackableControlRect(fRect, role: frame.ax.focusedRole) else {
            return
        }
        var ring = recentCompactFocusRings[key] ?? WindowFocusRing(windowTitle: title, entries: [])
        if ring.windowTitle != title {
            ring = WindowFocusRing(windowTitle: title, entries: [])
        }
        let snap = CompactFocusSnapshot(role: frame.ax.focusedRole, frame: fRect)
        ring.entries.removeAll { $0 == snap }
        ring.entries.append(snap)
        if ring.entries.count > Self.maxCompactFocusPerWindow {
            ring.entries.removeFirst(ring.entries.count - Self.maxCompactFocusPerWindow)
        }
        recentCompactFocusRings[key] = ring
        recentCompactFocusWindowOrder.removeAll { $0 == key }
        recentCompactFocusWindowOrder.append(key)
        if recentCompactFocusWindowOrder.count > Self.maxCompactFocusWindows {
            let evicted = recentCompactFocusWindowOrder.removeFirst()
            recentCompactFocusRings.removeValue(forKey: evicted)
        }
    }

    private func recentCompactFocusMatch(at pt: CGPoint, in frame: Observation) -> CompactFocusSnapshot? {
        let key = WindowBucketKey(pid: frame.pid, window: frame.windowID)
        guard let ring = recentCompactFocusRings[key],
              ring.windowTitle == frame.ax.windowTitle,
              !ring.entries.isEmpty else { return nil }
        if let exact = ring.entries.reversed().first(where: { $0.frame.contains(pt) }) {
            return exact
        }
        return ring.entries.reversed().first(where: { $0.frame.insetBy(dx: -8, dy: -8).contains(pt) })
    }

    private static let comboMenuFocusRoles: Set<String> = [
        "AXComboBox", "AXPopUpButton", "AXMenu"
    ]

    private static func modalStateSignature(of ax: AXContext) -> String {
        "\(ax.hasModalOrSheet ? 1 : 0):\(ax.modalSignature)"
    }

    private static func modalPresence(from signature: String) -> Bool? {
        let clean = signature.trimmed.lowercased()
        if clean.isEmpty || clean == "0" || clean == "false" || clean.hasPrefix("0:") {
            return false
        }
        if clean == "true" || clean.hasPrefix("1:") {
            return true
        }
        return true
    }

    private static func isLockEntryInvalidatedByAXTopology(_ entry: BlockedProposalEntry, in frame: Observation) -> Bool {
        guard frame.ax.axReadable else { return false }
        let isRootStalledEmptyTraversal = !frame.ax.axTraversalComplete &&
            !frame.ax.hasNonShellAXNode &&
            frame.ax.nonWindowControlCount == 0
        if !isRootStalledEmptyTraversal,
           let lockedCount = entry.lockedControlCount,
           abs(frame.ax.nonWindowControlCount - lockedCount) >= 2 {
            return true
        }
        if frame.ax.axFocusQueryClean, let lockedFocusRole = entry.lockedFocusRole {
            let wasCombo = comboMenuFocusRoles.contains(lockedFocusRole)
            let isCombo = comboMenuFocusRoles.contains(frame.ax.focusedRole)
            if wasCombo != isCombo {
                let isComboBlurOnly = entry.role == "AXComboBox" && lockedFocusRole == "AXComboBox" && !isCombo
                if !isComboBlurOnly {
                    return true
                }
            }
        }
        if let lockedModalSig = entry.lockedModalSignature,
           let wasModal = modalPresence(from: lockedModalSig) {
            if wasModal != frame.ax.hasModalOrSheet { return true }
            if wasModal && lockedModalSig.hasPrefix("1:") &&
               lockedModalSig != Self.modalStateSignature(of: frame.ax) {
                return true
            }
        }
        return false
    }

    private static func matchesProbationaryEntry(
        _ spot: ProbationaryReleasedSpot,
        at point: CGPoint,
        in frame: Observation
    ) -> Bool {
        guard spot.pid == frame.pid && spot.windowID == frame.windowID else { return false }
        if hypot(spot.x - point.x, spot.y - point.y) <= 15 { return true }
        if matchesWideControlWithinRadius(spot.hitFrame, role: spot.role, anchor: spot.point, point: point) {
            return true
        }
        return matchesCompactControlFrame(role: spot.role, hitFrame: spot.hitFrame, at: point)
    }

    private func matchesProbationarySpot(at point: CGPoint, in frame: Observation) -> Bool {
        probationaryReleasedSpots.contains { Self.matchesProbationaryEntry($0, at: point, in: frame) }
    }

    private mutating func removeProbationarySpots(near point: CGPoint, in frame: Observation) {
        probationaryReleasedSpots.removeAll { Self.matchesProbationaryEntry($0, at: point, in: frame) }
    }

    private func resolveCompactControlHit(
        at point: CGPoint,
        in frame: Observation,
        currentHit: AXItem? = nil,
        matchedSpot: StagnantSpot? = nil,
        explicitRole: String = "",
        explicitFrame: CGRect? = nil,
        allowFallback: Bool = false,
        fallbackAction: Action? = nil
    ) -> (role: String, frame: CGRect?, label: String) {
        let hits = frame.ax.items.filter { $0.frame.contains(point) && !$0.windowControl }
        let bestHit = hits.min(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })

        if let hit = currentHit,
           Self.compactControlRoles.contains(hit.role),
           Self.isTrackableControlRect(hit.frame, role: hit.role),
           hit.frame.contains(point) {
            return (hit.role, hit.frame, hit.label)
        }
        if let spot = matchedSpot,
           Self.compactControlRoles.contains(spot.role),
           let sRect = spot.hitFrame,
           Self.isTrackableControlRect(sRect, role: spot.role),
           sRect.contains(point) {
            return (spot.role, sRect, spot.label)
        }
        if !explicitRole.trimmed.isEmpty,
           Self.compactControlRoles.contains(explicitRole),
           let eRect = explicitFrame,
           Self.isTrackableControlRect(eRect, role: explicitRole),
           eRect.contains(point) {
            return (explicitRole, eRect, bestHit?.label ?? "")
        }
        if let best = bestHit,
           Self.compactControlRoles.contains(best.role),
           Self.isTrackableControlRect(best.frame, role: best.role) {
            return (best.role, best.frame, best.label)
        }
        if Self.compactControlRoles.contains(frame.ax.focusedRole),
           let fRect = frame.ax.focusedFrame,
           Self.isTrackableControlRect(fRect, role: frame.ax.focusedRole),
           fRect.contains(point) {
            return (frame.ax.focusedRole, fRect, bestHit?.label ?? "")
        }
        if let cached = recentCompactFocusMatch(at: point, in: frame) {
            return (cached.role, cached.frame, bestHit?.label ?? "")
        }
        if allowFallback {
            let fallbackFrame = currentHit?.frame ?? matchedSpot?.hitFrame ?? explicitFrame ?? bestHit?.frame
            let fallbackRole: String = {
                if let r = currentHit?.role, !r.isEmpty { return r }
                if let r = matchedSpot?.role, !r.isEmpty { return r }
                if !explicitRole.trimmed.isEmpty { return explicitRole }
                if let r = bestHit?.role, !r.isEmpty { return r }
                if let fallbackAction { return Self.hitRole(for: fallbackAction, in: frame) }
                return ""
            }()
            return (fallbackRole, fallbackFrame, currentHit?.label ?? matchedSpot?.label ?? bestHit?.label ?? "")
        }
        return (bestHit?.role ?? "", bestHit?.frame, bestHit?.label ?? "")
    }

    private mutating func upsertPingPongLock(
        at point: CGPoint,
        in frame: Observation,
        hitRole: String,
        hitFrame: CGRect?,
        lockedAtRevision: Int?,
        preservePermanentNilRevision: Bool = true,
        isProbationRelocked: Bool = false
    ) {
        let readable = frame.ax.axReadable
        let focusClean = readable && frame.ax.axFocusQueryClean
        let axDigest: Int? = readable ? FastBurstCycleDetector.axDigest(of: frame.ax) : nil
        let controlCount: Int? = readable ? frame.ax.nonWindowControlCount : nil
        let focusRole: String? = focusClean ? frame.ax.focusedRole : nil
        let modalSig: String? = readable ? Self.modalStateSignature(of: frame.ax) : nil

        if let lockIdx = pingPongLockedPoints.firstIndex(where: { Self.matchesLockedEntry($0, at: point, in: frame) }) {
            if let lockedAtRevision {
                if !preservePermanentNilRevision || pingPongLockedPoints[lockIdx].lockedAtRevision != nil {
                    pingPongLockedPoints[lockIdx].lockedAtRevision = lockedAtRevision
                    pingPongLockedPoints[lockIdx].isProbationRelocked =
                        pingPongLockedPoints[lockIdx].isProbationRelocked || isProbationRelocked
                }
            } else {
                pingPongLockedPoints[lockIdx].lockedAtRevision = nil
                pingPongLockedPoints[lockIdx].isProbationRelocked = false
            }
            if pingPongLockedPoints[lockIdx].hitFrame == nil, let hitFrame {
                pingPongLockedPoints[lockIdx].hitFrame = hitFrame
            }
            if pingPongLockedPoints[lockIdx].role.isEmpty, !hitRole.isEmpty {
                pingPongLockedPoints[lockIdx].role = hitRole
            }
            if let axDigest {
                pingPongLockedPoints[lockIdx].lockedAXDigest = axDigest
            }
            if let controlCount {
                pingPongLockedPoints[lockIdx].lockedControlCount = controlCount
            }
            if let focusRole {
                pingPongLockedPoints[lockIdx].lockedFocusRole = focusRole
            }
            if let modalSig {
                pingPongLockedPoints[lockIdx].lockedModalSignature = modalSig
            }
        } else {
            pingPongLockedPoints.append(BlockedProposalEntry(
                pid: frame.pid,
                window: frame.windowID,
                point: point,
                lockedAtRevision: lockedAtRevision,
                hitFrame: hitFrame,
                role: hitRole,
                lockedAXDigest: axDigest,
                lockedControlCount: controlCount,
                lockedFocusRole: focusRole,
                lockedModalSignature: modalSig,
                isProbationRelocked: lockedAtRevision != nil ? isProbationRelocked : false
            ))
        }
    }

    private static func sharesSpotOrWideControl(
        role: String,
        hitFrame: CGRect?,
        anchor: CGPoint,
        _ a: CGPoint,
        _ b: CGPoint
    ) -> Bool {
        if matchesCompactControlFrame(role: role, hitFrame: hitFrame, at: a) &&
           matchesCompactControlFrame(role: role, hitFrame: hitFrame, at: b) {
            return true
        }
        return matchesWideControlWithinRadius(hitFrame, role: role, anchor: anchor, point: a) &&
            matchesWideControlWithinRadius(hitFrame, role: role, anchor: anchor, point: b)
    }

    private func pointsShareRecordedCompactControl(_ a: CGPoint, _ b: CGPoint, in frame: Observation) -> Bool {
        if stagnantClicks.contains(where: {
            $0.pid == frame.pid && $0.window == frame.windowID &&
            Self.sharesSpotOrWideControl(role: $0.role, hitFrame: $0.hitFrame, anchor: $0.point, a, b)
        }) {
            return true
        }
        if protectedStagnantClicks.contains(where: {
            $0.pid == frame.pid && $0.window == frame.windowID &&
            Self.sharesSpotOrWideControl(role: $0.role, hitFrame: $0.hitFrame, anchor: $0.point, a, b)
        }) {
            return true
        }
        return pingPongLockedPoints.contains(where: {
            $0.pid == frame.pid && $0.window == frame.windowID &&
            !Self.isLockEntryInvalidatedByAXTopology($0, in: frame) &&
            Self.sharesSpotOrWideControl(role: $0.role, hitFrame: $0.hitFrame, anchor: $0.point, a, b)
        })
    }

    private static func matchesWideControlWithinRadius(_ rect: CGRect?, role: String, anchor: CGPoint, point: CGPoint) -> Bool {
        guard let rect, !rect.isEmpty, rect.contains(point),
              isWideInputBarRect(rect, role: role) else { return false }
        return hypot(anchor.x - point.x, anchor.y - point.y) <= 42.0
    }

    private static func matchesLockedEntry(_ entry: BlockedProposalEntry, at point: CGPoint, in frame: Observation) -> Bool {
        guard entry.pid == frame.pid && entry.window == frame.windowID else { return false }
        if hypot(entry.point.x - point.x, entry.point.y - point.y) < 15 { return true }
        if matchesWideControlWithinRadius(entry.hitFrame, role: entry.role, anchor: entry.point, point: point) {
            return true
        }
        if matchesCompactControlFrame(role: entry.role, hitFrame: entry.hitFrame, at: point) {
            return true
        }
        return false
    }

    private static func matchesSpot(_ spot: StagnantSpot, at point: CGPoint, in frame: Observation) -> Bool {
        guard spot.pid == frame.pid && spot.window == frame.windowID else { return false }
        if hypot(spot.point.x - point.x, spot.point.y - point.y) < 15 { return true }
        if spot.isHighRiskOrToggle || spot.riskLevel == .high,
           let rect = spot.hitFrame, !rect.isEmpty, rect.contains(point) {
            return true
        }
        if matchesWideControlWithinRadius(spot.hitFrame, role: spot.role, anchor: spot.point, point: point) {
            return true
        }
        if matchesCompactControlFrame(role: spot.role, hitFrame: spot.hitFrame, at: point) {
            return true
        }
        return false
    }

    func actualClicks(near point: CGPoint, in frame: Observation) -> Int {
        guard actualClickCount > 0 else { return 0 }
        if let hit = protectedStagnantClicks.first(where: { Self.matchesSpot($0, at: point, in: frame) }) {
            return min(hit.currentTurnClicks, actualClickCount)
        }
        if let hit = stagnantClicks.first(where: { Self.matchesSpot($0, at: point, in: frame) }) {
            return min(hit.currentTurnClicks, actualClickCount)
        }
        return 0
    }

    func priorTurnSpotClicks(near point: CGPoint, in frame: Observation) -> Int {
        if let hit = protectedStagnantClicks.first(where: { Self.matchesSpot($0, at: point, in: frame) }) {
            return hit.priorTurnClicks + max(0, hit.actualClicks - hit.currentTurnClicks)
        }
        if let hit = stagnantClicks.first(where: { Self.matchesSpot($0, at: point, in: frame) }) {
            return hit.priorTurnClicks + max(0, hit.actualClicks - hit.currentTurnClicks)
        }
        return 0
    }

    func blockedRepeatSpotDescription(actualClicks: Int, priorTurnClicks: Int, blockedRepeats: Int) -> String {
        if actualClicks > 0 {
            return "该位置已实际点击 \(actualClicks) 次，连续拦截重复提议 \(blockedRepeats) 次"
        }
        if priorTurnClicks > 0 {
            return "本轮尚未实际点击该位置（上轮曾点击 \(priorTurnClicks) 次未确认生效），连续拦截重复提议 \(blockedRepeats) 次"
        }
        return "本轮尚未实际点击该位置（该位置处于防重复锁定），连续拦截重复提议 \(blockedRepeats) 次"
    }

    func isBlockedPingPong(_ a: Action, in frame: Observation) -> Bool {
        guard [.click, .clickElement].contains(a.kind),
              let point = try? a.target(in: frame) else { return false }
        return pingPongLockedPoints.contains { entry in
            (entry.lockedAtRevision == nil || interactionStateRevision <= entry.lockedAtRevision!) &&
            !Self.isLockEntryInvalidatedByAXTopology(entry, in: frame) &&
            Self.matchesLockedEntry(entry, at: point, in: frame)
        }
    }

    /// Locks all endpoints of a detected oscillating control cycle at the current
    /// `interactionStateRevision` so neither endpoint can self-unlock via `.controlOnly`
    /// clicks; survives until a genuine `.substantive` step advances `interactionStateRevision`.
    mutating func lockOscillatingCycle(points: [CGPoint], in frame: Observation) {
        guard !points.isEmpty else { return }
        for pt in points {
            guard pt.x.isFinite, pt.y.isFinite else { continue }
            let resolved = resolveCompactControlHit(at: pt, in: frame)
            if let idx = stagnantClicks.firstIndex(where: { Self.matchesSpot($0, at: pt, in: frame) }) {
                let prev = stagnantClicks[idx]
                stagnantClicks[idx] = StagnantSpot(
                    pid: prev.pid,
                    window: prev.window,
                    point: prev.point,
                    unit: prev.unit,
                    hitFrame: prev.hitFrame ?? resolved.frame,
                    riskLevel: prev.riskLevel,
                    isHighRiskOrToggle: prev.isHighRiskOrToggle,
                    role: prev.role.isEmpty ? resolved.role : prev.role,
                    label: prev.label.isEmpty ? resolved.label : prev.label,
                    recordedStateRevision: interactionStateRevision,
                    triggerPoint: prev.triggerPoint,
                    actualClicks: prev.actualClicks + 1,
                    failedAfterNonClickContextCount: prev.failedAfterNonClickContextCount,
                    priorTurnClicks: prev.priorTurnClicks,
                    currentTurnClicks: prev.currentTurnClicks
                )
            } else {
                stagnantClicks.append(StagnantSpot(
                    pid: frame.pid,
                    window: frame.windowID,
                    point: pt,
                    unit: UnitPoint(pt, in: frame.bounds),
                    hitFrame: resolved.frame,
                    riskLevel: .low,
                    isHighRiskOrToggle: false,
                    role: resolved.role,
                    label: resolved.label,
                    recordedStateRevision: interactionStateRevision,
                    triggerPoint: nil,
                    actualClicks: 1,
                    failedAfterNonClickContextCount: 0,
                    priorTurnClicks: 0,
                    currentTurnClicks: actualClickCount > 0 ? 1 : 0
                ))
                if stagnantClicks.count > Self.maxStagnantSpots {
                    if let supersededIdx = stagnantClicks.firstIndex(where: { $0.recordedStateRevision < interactionStateRevision }) {
                        stagnantClicks.remove(at: supersededIdx)
                    } else if stagnantClicks.count > Self.maxStagnantSpots {
                        stagnantClicks.removeFirst(stagnantClicks.count - Self.maxStagnantSpots)
                    }
                }
            }

            upsertPingPongLock(
                at: pt,
                in: frame,
                hitRole: resolved.role,
                hitFrame: resolved.frame,
                lockedAtRevision: interactionStateRevision
            )
        }
    }

    func exportCarryover() -> ProgressCarryover {
        func mapSpot(_ s: StagnantSpot) -> ProgressCarryover.Spot {
            ProgressCarryover.Spot(
                pid: s.pid, window: s.window, point: s.point, unit: s.unit,
                hitFrame: s.hitFrame, riskLevel: s.riskLevel, isHighRiskOrToggle: s.isHighRiskOrToggle,
                role: s.role, label: s.label, recordedStateRevision: s.recordedStateRevision,
                triggerPoint: s.triggerPoint, actualClicks: s.actualClicks,
                failedAfterNonClickContextCount: s.failedAfterNonClickContextCount,
                priorTurnClicks: s.priorTurnClicks
            )
        }
        return ProgressCarryover(
            interactionStateRevision: interactionStateRevision,
            stagnantClicks: stagnantClicks.map(mapSpot),
            protectedStagnantClicks: protectedStagnantClicks.map(mapSpot),
            pingPongPairs: pingPongPairs.map {
                ProgressCarryover.Pair(pid: $0.pid, window: $0.window, triggerPoint: $0.triggerPoint, stagnantPoint: $0.stagnantPoint)
            },
            pingPongLockedPoints: pingPongLockedPoints.map {
                ProgressCarryover.LockedPoint(
                    pid: $0.pid, window: $0.window, point: $0.point,
                    lockedAtRevision: $0.lockedAtRevision, hitFrame: $0.hitFrame, role: $0.role,
                    lockedAXDigest: $0.lockedAXDigest, lockedControlCount: $0.lockedControlCount,
                    lockedFocusRole: $0.lockedFocusRole, lockedModalSignature: $0.lockedModalSignature,
                    isProbationRelocked: $0.isProbationRelocked
                )
            },
            probationaryReleasedSpots: probationaryReleasedSpots
        )
    }

    mutating func hydrate(from carryover: ProgressCarryover) {
        func unmapSpot(_ s: ProgressCarryover.Spot) -> StagnantSpot {
            StagnantSpot(
                pid: s.pid, window: s.window, point: s.point, unit: s.unit,
                hitFrame: s.hitFrame, riskLevel: s.riskLevel, isHighRiskOrToggle: s.isHighRiskOrToggle,
                role: s.role, label: s.label, recordedStateRevision: s.recordedStateRevision,
                triggerPoint: s.triggerPoint, actualClicks: s.actualClicks,
                failedAfterNonClickContextCount: s.failedAfterNonClickContextCount,
                priorTurnClicks: s.priorTurnClicks,
                currentTurnClicks: 0
            )
        }
        interactionStateRevision = max(interactionStateRevision, carryover.interactionStateRevision)
        stagnantClicks = carryover.stagnantClicks.map(unmapSpot)
        protectedStagnantClicks = carryover.protectedStagnantClicks.map(unmapSpot)
        pingPongPairs = carryover.pingPongPairs.map {
            PingPongPair(pid: $0.pid, window: $0.window, triggerPoint: $0.triggerPoint, stagnantPoint: $0.stagnantPoint)
        }
        pingPongLockedPoints = carryover.pingPongLockedPoints.map {
            BlockedProposalEntry(
                pid: $0.pid, window: $0.window, point: $0.point,
                lockedAtRevision: $0.lockedAtRevision, hitFrame: $0.hitFrame, role: $0.role,
                lockedAXDigest: $0.lockedAXDigest, lockedControlCount: $0.lockedControlCount,
                lockedFocusRole: $0.lockedFocusRole, lockedModalSignature: $0.lockedModalSignature,
                isProbationRelocked: $0.isProbationRelocked
            )
        }
        probationaryReleasedSpots = carryover.probationaryReleasedSpots
    }

    mutating func hydrateForFreshUserTurn(
        from carryover: ProgressCarryover,
        releaseProbationRelocked: Bool = false
    ) {
        hydrate(from: carryover.clearingTransientLocksForFreshUserTurn(
            retainProbationary: true,
            releaseProbationRelocked: releaseProbationRelocked
        ))
    }

    mutating func clearProbationaryAndRelockedOnSubstantiveAdvance() {
        probationaryReleasedSpots.removeAll()
        pingPongLockedPoints.removeAll { $0.isProbationRelocked }
    }

    func uselessRepeat(_ a: Action, in frame: Observation, currentHit: AXItem? = nil) -> Bool {
        guard [.click, .clickElement].contains(a.kind),
              let point = try? a.target(in: frame) else { return false }
        // Protected high-risk / send / submit / pay / delete / toggle spots NEVER auto-release and NEVER evict.
        if protectedStagnantClicks.contains(where: { Self.matchesSpot($0, at: point, in: frame) }) {
            return true
        }
        let matchingLocks = pingPongLockedPoints.filter {
            ($0.lockedAtRevision == nil || interactionStateRevision <= $0.lockedAtRevision!) &&
            Self.matchesLockedEntry($0, at: point, in: frame)
        }
        if matchingLocks.contains(where: { !Self.isLockEntryInvalidatedByAXTopology($0, in: frame) }) {
            return true
        }
        let invalidatedByTopology = !matchingLocks.isEmpty &&
            matchingLocks.allSatisfy { Self.isLockEntryInvalidatedByAXTopology($0, in: frame) }
        guard let spot = stagnantClicks.first(where: { Self.matchesSpot($0, at: point, in: frame) }) else {
            return false
        }
        let currentRole = currentHit?.role ?? spot.role
        let currentLabel = currentHit?.label ?? spot.label
        let isProtectedNow = spot.isHighRiskOrToggle ||
            spot.riskLevel == .high ||
            Self.isDeleteOrSendingClick(a, in: frame, explicitLabel: currentLabel) ||
            Self.isToggleOrProtectedControl(role: currentRole, label: currentLabel)
        if isProtectedNow {
            return true
        }
        if invalidatedByTopology {
            return false
        }
        // Prevent non-click oscillation bypass (e.g. Click B fails <-> Key DOWN succeeds endlessly):
        // after >=2 failed attempts at the same spot immediately following non-click actions, keep blocked.
        if lastAdvanceWasNonClick && spot.failedAfterNonClickContextCount >= 2 {
            return true
        }
        // Only allow reusing a previously stagnant low-risk spot if our own substantive interaction
        // on a DIFFERENT target object advanced `interactionStateRevision` since this spot failed.
        if interactionStateRevision > spot.recordedStateRevision {
            // Guard against A<->B ping-pong scoped strictly to the exact (A, B) pair so unrelated tools stay free.
            if let lastEff = lastEffectiveInteractionPoint,
               lastEff.pid == frame.pid && lastEff.window == frame.windowID {
                let repeatsPingPong = pingPongPairs.contains { pair in
                    pair.pid == frame.pid &&
                    pair.window == frame.windowID &&
                    hypot(pair.triggerPoint.x - lastEff.point.x, pair.triggerPoint.y - lastEff.point.y) < 24 &&
                    (hypot(pair.stagnantPoint.x - point.x, pair.stagnantPoint.y - point.y) < 15 ||
                     pointsShareRecordedCompactControl(pair.stagnantPoint, point, in: frame))
                }
                if repeatsPingPong {
                    return true
                }
            }
            return false
        }
        return true
    }

    mutating func recordBlockedRepeat(_ a: Action, in frame: Observation, currentHit: AXItem? = nil, maxConsecutiveLimit: Int = 3) -> BlockedRepeatVerdict {
        blockedRepeatCount += 1
        let pt = (try? a.target(in: frame)) ?? frame.bounds.center
        // Track consecutive repeats per-spot so obeying [BLOCKED] and moving to a different spot starts fresh.
        let sameAsLastBlocked = lastBlockedPoint.map {
            $0.pid == frame.pid && $0.window == frame.windowID &&
            (hypot($0.point.x - pt.x, $0.point.y - pt.y) < 15 ||
             pointsShareRecordedCompactControl($0.point, pt, in: frame))
        } ?? false
        consecutiveBlockedRepeats = sameAsLastBlocked ? (consecutiveBlockedRepeats + 1) : 1
        lastBlockedPoint = (pid: frame.pid, window: frame.windowID, point: pt)

        let clicksAtSpot = actualClicks(near: pt, in: frame)
        recentBlockedProposals.append(BlockedProposalEntry(pid: frame.pid, window: frame.windowID, point: pt))
        if recentBlockedProposals.count > 12 {
            recentBlockedProposals.removeFirst(recentBlockedProposals.count - 12)
        }
        // Detect A (effective) -> B (blocked) -> A (effective) -> B (blocked) ping-pong
        if let lastEff = lastEffectiveInteractionPoint,
           lastEff.pid == frame.pid && lastEff.window == frame.windowID {
            let matchesPriorPair = pingPongPairs.contains { pair in
                pair.pid == frame.pid &&
                pair.window == frame.windowID &&
                hypot(pair.triggerPoint.x - lastEff.point.x, pair.triggerPoint.y - lastEff.point.y) < 24 &&
                (hypot(pair.stagnantPoint.x - pt.x, pair.stagnantPoint.y - pt.y) < 15 ||
                 pointsShareRecordedCompactControl(pair.stagnantPoint, pt, in: frame))
            }
            if matchesPriorPair {
                let matchedSpot = stagnantClicks.first(where: { Self.matchesSpot($0, at: pt, in: frame) })
                let resolved = resolveCompactControlHit(
                    at: pt,
                    in: frame,
                    currentHit: currentHit,
                    matchedSpot: matchedSpot,
                    allowFallback: true,
                    fallbackAction: a
                )
                upsertPingPongLock(
                    at: pt,
                    in: frame,
                    hitRole: resolved.role,
                    hitFrame: resolved.frame,
                    lockedAtRevision: nil
                )
                if consecutiveBlockedRepeats >= maxConsecutiveLimit {
                    return .exhausted(actualClicks: clicksAtSpot, blockedRepeats: consecutiveBlockedRepeats)
                }
                return .pingPongDetected(actualClicks: clicksAtSpot, blockedRepeats: consecutiveBlockedRepeats)
            }
        }
        _ = currentHit
        if consecutiveBlockedRepeats >= maxConsecutiveLimit {
            return .exhausted(actualClicks: clicksAtSpot, blockedRepeats: consecutiveBlockedRepeats)
        }
        if consecutiveBlockedRepeats == 1 {
            return .firstIntercept(actualClicks: clicksAtSpot, blockedRepeats: consecutiveBlockedRepeats)
        }
        return .repeatedIntercept(actualClicks: clicksAtSpot, blockedRepeats: consecutiveBlockedRepeats)
    }

    mutating func resetConsecutiveBlockedRepeats() {
        consecutiveBlockedRepeats = 0
        lastBlockedPoint = nil
    }

    func deadZoneSummary(for frame: Observation) -> String? {
        deadZoneSummary(for: frame, coordinateSpace: .norm1000)
    }
    func deadZoneSummary(for frame: Observation, coordinateSpace: ProviderCapabilities.CoordinateSpace) -> String? {
        let protectedMatches = protectedStagnantClicks.filter { $0.pid == frame.pid && $0.window == frame.windowID }
        let lowRiskMatches = stagnantClicks.filter { spot in
            guard spot.pid == frame.pid && spot.window == frame.windowID else { return false }
            let matchingLocks = pingPongLockedPoints.filter {
                $0.pid == spot.pid && $0.window == spot.window &&
                ($0.lockedAtRevision == nil || interactionStateRevision <= $0.lockedAtRevision!) &&
                Self.matchesLockedEntry($0, at: spot.point, in: frame)
            }
            if matchingLocks.contains(where: { !Self.isLockEntryInvalidatedByAXTopology($0, in: frame) }) {
                return true
            }
            if !matchingLocks.isEmpty && matchingLocks.allSatisfy({ Self.isLockEntryInvalidatedByAXTopology($0, in: frame) }) {
                return false
            }
            return spot.recordedStateRevision >= interactionStateRevision ||
                (lastAdvanceWasNonClick && spot.failedAfterNonClickContextCount >= 2)
        }
        let matches = protectedMatches + lowRiskMatches
        guard !matches.isEmpty else { return nil }
        let pw = frame.picture.image.width
        let ph = frame.picture.image.height
        let usePixels = coordinateSpace == .imagePixels && pw > 0 && ph > 0
        let coords = matches.suffix(Self.maxStagnantSpots).map { spot -> String in
            if usePixels {
                let px = Int((Double(spot.unit.x) / 1000.0 * Double(pw)).rounded())
                let py = Int((Double(spot.unit.y) / 1000.0 * Double(ph)).rounded())
                return "(\(px),\(py))"
            }
            return "(\(spot.unit.x),\(spot.unit.y))"
        }.joined(separator: "、")
        return "【无效落点禁区】本窗口以下坐标在当前状态下已验证点击未生效，严禁重复点击：\(coords)"
    }
    private mutating func recordStagnantClick(
        _ point: CGPoint,
        in frame: Observation,
        action: Action,
        riskLevel: RiskLevel,
        targetRole: String,
        targetLabel: String,
        hitFrame: CGRect?
    ) {
        pingPongLockedPoints.removeAll {
            Self.matchesLockedEntry($0, at: point, in: frame) &&
            Self.isLockEntryInvalidatedByAXTopology($0, in: frame)
        }
        let baseRole = Self.hitRole(for: action, in: frame, explicitRole: targetRole)
        let resolvedLabel = Self.hitLabel(for: action, in: frame, explicitLabel: targetLabel)
        let baseFrame: CGRect? = hitFrame ?? {
            if let id = action.id {
                return frame.ax.items.first(where: { $0.id == id })?.frame
            }
            let hits = frame.ax.items.filter { $0.frame.contains(point) && !$0.windowControl }
            return hits.min(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })?.frame
        }()
        let focusedCompactFallback: (role: String, frame: CGRect)? = {
            let genericRoles: Set<String> = ["", "AXGroup", "AXWebArea", "AXScrollArea", "AXUnknown"]
            guard genericRoles.contains(baseRole),
                  Self.compactControlRoles.contains(frame.ax.focusedRole),
                  let fRect = frame.ax.focusedFrame,
                  Self.isTrackableControlRect(fRect, role: frame.ax.focusedRole),
                  fRect.contains(point) else { return nil }
            return (frame.ax.focusedRole, fRect)
        }()
        let resolvedRole = focusedCompactFallback?.role ?? baseRole
        let resolvedFrame = focusedCompactFallback?.frame ?? baseFrame
        let highRiskOrToggle = riskLevel == .high ||
            Self.isDeleteOrSendingClick(action, in: frame, explicitLabel: resolvedLabel) ||
            Self.isToggleOrProtectedControl(role: resolvedRole, label: resolvedLabel)
        let triggerPt: CGPoint? = {
            guard let lastEff = lastEffectiveInteractionPoint,
                  lastEff.pid == frame.pid && lastEff.window == frame.windowID,
                  hypot(lastEff.point.x - point.x, lastEff.point.y - point.y) >= 24 else { return nil }
            return lastEff.point
        }()
        if let triggerPt {
            let pairExists = pingPongPairs.contains {
                $0.pid == frame.pid && $0.window == frame.windowID &&
                hypot($0.triggerPoint.x - triggerPt.x, $0.triggerPoint.y - triggerPt.y) < 24 &&
                (hypot($0.stagnantPoint.x - point.x, $0.stagnantPoint.y - point.y) < 15 ||
                 pointsShareRecordedCompactControl($0.stagnantPoint, point, in: frame))
            }
            if !pairExists {
                pingPongPairs.append(PingPongPair(pid: frame.pid, window: frame.windowID, triggerPoint: triggerPt, stagnantPoint: point))
                if pingPongPairs.count > 12 { pingPongPairs.removeFirst(pingPongPairs.count - 12) }
            }
        }
        if highRiskOrToggle {
            if let idx = protectedStagnantClicks.firstIndex(where: { Self.matchesSpot($0, at: point, in: frame) }) {
                let prev = protectedStagnantClicks[idx]
                protectedStagnantClicks[idx] = StagnantSpot(
                    pid: prev.pid, window: prev.window, point: prev.point, unit: prev.unit,
                    hitFrame: prev.hitFrame ?? resolvedFrame,
                    riskLevel: .high, isHighRiskOrToggle: true,
                    role: resolvedRole.isEmpty ? prev.role : resolvedRole,
                    label: resolvedLabel.isEmpty ? prev.label : resolvedLabel,
                    recordedStateRevision: interactionStateRevision,
                    triggerPoint: triggerPt ?? prev.triggerPoint,
                    actualClicks: prev.actualClicks + 1,
                    failedAfterNonClickContextCount: prev.failedAfterNonClickContextCount,
                    priorTurnClicks: prev.priorTurnClicks,
                    currentTurnClicks: prev.currentTurnClicks + 1
                )
            } else {
                protectedStagnantClicks.append(StagnantSpot(
                    pid: frame.pid, window: frame.windowID, point: point, unit: UnitPoint(point, in: frame.bounds),
                    hitFrame: resolvedFrame, riskLevel: riskLevel, isHighRiskOrToggle: true,
                    role: resolvedRole, label: resolvedLabel,
                    recordedStateRevision: interactionStateRevision, triggerPoint: triggerPt,
                    actualClicks: 1, failedAfterNonClickContextCount: 0, priorTurnClicks: 0, currentTurnClicks: 1
                ))
            }
            return
        }
        if let idx = stagnantClicks.firstIndex(where: { Self.matchesSpot($0, at: point, in: frame) }) {
            let prev = stagnantClicks[idx]
            stagnantClicks[idx] = StagnantSpot(
                pid: prev.pid,
                window: prev.window,
                point: prev.point,
                unit: prev.unit,
                hitFrame: prev.hitFrame ?? resolvedFrame,
                riskLevel: riskLevel,
                isHighRiskOrToggle: false,
                role: resolvedRole.isEmpty ? prev.role : resolvedRole,
                label: resolvedLabel.isEmpty ? prev.label : resolvedLabel,
                recordedStateRevision: interactionStateRevision,
                triggerPoint: triggerPt ?? prev.triggerPoint,
                actualClicks: prev.actualClicks + 1,
                failedAfterNonClickContextCount: prev.failedAfterNonClickContextCount + (lastAdvanceWasNonClick ? 1 : 0),
                priorTurnClicks: prev.priorTurnClicks,
                currentTurnClicks: prev.currentTurnClicks + 1
            )
            return
        }
        stagnantClicks.append(StagnantSpot(
            pid: frame.pid,
            window: frame.windowID,
            point: point,
            unit: UnitPoint(point, in: frame.bounds),
            hitFrame: resolvedFrame,
            riskLevel: riskLevel,
            isHighRiskOrToggle: false,
            role: resolvedRole,
            label: resolvedLabel,
            recordedStateRevision: interactionStateRevision,
            triggerPoint: triggerPt,
            actualClicks: 1,
            failedAfterNonClickContextCount: lastAdvanceWasNonClick ? 1 : 0,
            priorTurnClicks: 0,
            currentTurnClicks: 1
        ))
        // Evict superseded low-risk spots first, then oldest low-risk spot; protected spots live separately and never evict.
        if stagnantClicks.count > Self.maxStagnantSpots {
            if let supersededIdx = stagnantClicks.firstIndex(where: { $0.recordedStateRevision < interactionStateRevision }) {
                stagnantClicks.remove(at: supersededIdx)
            }
            if stagnantClicks.count > Self.maxStagnantSpots {
                stagnantClicks.removeFirst(stagnantClicks.count - Self.maxStagnantSpots)
            }
        }
    }
    mutating func clearTransientLocks(overlapping rect: CGRect, in frame: Observation) {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              !rect.isNull, !rect.isEmpty else { return }
        let expanded = rect.insetBy(dx: -4, dy: -4)
        let nearPointExpanded = expanded.insetBy(dx: -15, dy: -15)
        let wideBarPointExpanded = expanded.insetBy(dx: -42, dy: -42)
        func overlaps(_ point: CGPoint, _ hitFrame: CGRect?, _ role: String) -> Bool {
            if nearPointExpanded.contains(point) { return true }
            guard let hf = hitFrame, !hf.isNull, !hf.isEmpty else { return false }
            if Self.isWideInputBarRect(hf, role: role), hf.intersects(expanded) {
                return wideBarPointExpanded.contains(point)
            }
            if Self.compactControlRoles.contains(role),
               Self.isCompactControlRect(hf, role: role),
               hf.intersects(expanded) {
                return true
            }
            return false
        }
        stagnantClicks.removeAll { spot in
            spot.pid == frame.pid && spot.window == frame.windowID &&
            overlaps(spot.point, spot.hitFrame, spot.role)
        }
        pingPongLockedPoints.removeAll { entry in
            entry.pid == frame.pid && entry.window == frame.windowID &&
            overlaps(entry.point, entry.hitFrame, entry.role) &&
            !protectedStagnantClicks.contains(where: { Self.matchesSpot($0, at: entry.point, in: frame) })
        }
        pingPongPairs.removeAll { pair in
            pair.pid == frame.pid && pair.window == frame.windowID &&
            nearPointExpanded.contains(pair.stagnantPoint)
        }
        probationaryReleasedSpots.removeAll { spot in
            spot.pid == frame.pid && spot.windowID == frame.windowID &&
            overlaps(spot.point, spot.hitFrame, spot.role)
        }
        if let lb = lastBlockedPoint,
           lb.pid == frame.pid, lb.window == frame.windowID,
           nearPointExpanded.contains(lb.point) {
            lastBlockedPoint = nil
            consecutiveBlockedRepeats = 0
        }
    }

    private mutating func releaseStagnantClicks(near point: CGPoint, in frame: Observation) {
        stagnantClicks.removeAll { Self.matchesSpot($0, at: point, in: frame) }
        protectedStagnantClicks.removeAll { Self.matchesSpot($0, at: point, in: frame) }
        pingPongLockedPoints.removeAll { Self.matchesLockedEntry($0, at: point, in: frame) }
        removeProbationarySpots(near: point, in: frame)
    }

    /// Handles a dispatched click that produced no confirmed change (`changed == false`).
    /// Returns `true` when the miss received a 1-shot cooldown exemption (`ineffective` unchanged).
    private mutating func recordClickNoChange(
        at point: CGPoint,
        in old: Observation,
        action: Action,
        riskLevel: RiskLevel,
        targetRole: String,
        targetLabel: String,
        hitFrame: CGRect?,
        isWindowControlHit: Bool,
        axTargetDisabled: Bool,
        allowProbationaryRelock: Bool
    ) -> Bool {
        let resolvedRole = Self.hitRole(for: action, in: old, explicitRole: targetRole)
        let resolvedLabel = Self.hitLabel(for: action, in: old, explicitLabel: targetLabel)
        let isWindowChrome = isWindowControlHit || old.ax.items.contains { $0.windowControl && $0.frame.contains(point) }
        let isHighRiskOrProtected = riskLevel == .high ||
            Self.isDeleteOrSendingClick(action, in: old, explicitLabel: resolvedLabel) ||
            Self.isToggleOrProtectedControl(role: resolvedRole, label: resolvedLabel) ||
            isWindowChrome
        let isProbationarySpot = matchesProbationarySpot(at: point, in: old)
        if !isHighRiskOrProtected && !(isProbationarySpot && allowProbationaryRelock) && !lastClickWasCooldownTransient && axTargetDisabled && !hasExemptedCooldownSpot(at: point, in: old) {
            lastClickWasCooldownTransient = true
            lastStepExemptedCooldown = true
            recordExemptedCooldownSpot(at: point, in: old)
            return true
        }
        lastClickWasCooldownTransient = false
        lastStepExemptedCooldown = false
        recordStagnantClick(
            point,
            in: old,
            action: action,
            riskLevel: riskLevel,
            targetRole: targetRole,
            targetLabel: targetLabel,
            hitFrame: hitFrame
        )
        if allowProbationaryRelock && isProbationarySpot {
            removeProbationarySpots(near: point, in: old)
            if !isHighRiskOrProtected {
                let hit = resolveCompactControlHit(
                    at: point,
                    in: old,
                    explicitRole: targetRole,
                    explicitFrame: hitFrame,
                    allowFallback: true,
                    fallbackAction: action
                )
                upsertPingPongLock(
                    at: point,
                    in: old,
                    hitRole: hit.role,
                    hitFrame: hit.frame,
                    lockedAtRevision: interactionStateRevision,
                    preservePermanentNilRevision: true,
                    isProbationRelocked: true
                )
            }
        }
        return false
    }
    private mutating func recordSubstantiveStateAdvance(
        after action: Action,
        before old: Observation,
        point: CGPoint?,
        evidence: ActionFeedback.Evidence?,
        isWindowControlHit: Bool,
        progressTier: ProgressTier = .substantive,
        targetRole: String = "",
        isEditorLocalMutation: Bool = false,
        isNavigationChromePrep: Bool = false
    ) {
        if isNavigationChromePrep { return }
        // Only genuine `.substantive` progress may advance `interactionStateRevision`.
        // Passive background/loading, scroll, wait, control-only toggles, or window-chrome controls NEVER advance interactive context.
        guard progressTier == .substantive, action.effect, action.kind != .scroll else { return }
        if let evidence, [.background, .loading, .unchanged].contains(evidence) { return }
        if let pt = point, [.click, .clickElement].contains(action.kind) {
            let isWindowChrome = isWindowControlHit || old.ax.items.contains { $0.windowControl && $0.frame.contains(pt) }
            if isWindowChrome { return }
            let hitToolbarHighlightOnly: Bool = {
                if let ev = evidence, ev == .focus || ev == .focusReady || ev == .editor ||
                    ev == .target || ev == .content || ev == .controls || ev == .window || ev == .title || ev == .output {
                    return false
                }
                return evidence != nil
            }()
            if hitToolbarHighlightOnly { return }
            let distinctFromStagnant = stagnantClicks.isEmpty || stagnantClicks.allSatisfy {
                $0.pid != old.pid || $0.window != old.windowID ||
                (hypot($0.point.x - pt.x, $0.point.y - pt.y) >= 24 &&
                 !Self.matchesCompactControlFrame(role: $0.role, hitFrame: $0.hitFrame, at: pt))
            }
            if distinctFromStagnant {
                // Always advance state revision for distinct effective target clicks; exact (A, B) ping-pong
                // is checked per-pair inside `uselessRepeat` so P1 never poisons unrelated tools C.
                lastEffectiveInteractionPoint = (pid: old.pid, window: old.windowID, point: pt)
                lastAdvanceWasNonClick = false
                if !(isEditorLocalMutation && !pingPongLockedPoints.isEmpty) {
                    interactionStateRevision += 1
                }
            }
        } else if [.text, .drag, .stroke, .follow, .key, .search, .activate, .shell].contains(action.kind) {
            // Exclude passive full-window `.screen` noise on non-editable `.key`/`.drag`/`.stroke`
            // (e.g. background video motion or distant web notification).
            if let ev = evidence, ev == .screen, [.key, .drag, .stroke].contains(action.kind) {
                if action.kind == .key && !TextInputGate.isEditableFocus(in: old) {
                    return
                }
                // For drag/stroke, `.target` proves local stroke area changed; pure `.screen` outside stroke box is passive.
                if [.drag, .stroke].contains(action.kind) {
                    return
                }
            }
            // Keep `interactionStateRevision` frozen on editor-local clear/submit keys, search/combo `.text`,
            // or caller-flagged editor-local mutations while cycle locks are active so search loops cannot self-unlock.
            let isEditorClearOrSubmitKey: Bool = {
                guard action.kind == .key else { return false }
                let norm = (action.keys ?? [])
                    .map { $0.trimmed.uppercased() }
                    .filter { !$0.isEmpty }
                    .sorted()
                let matchesKey =
                    norm == ["BACKSPACE"] || norm == ["DELETE"] || norm == ["FORWARD_DELETE"] ||
                    norm == ["A", "CMD"] || norm == ["CMD", "X"] || norm == ["BACKSPACE", "CMD"] ||
                    norm == ["RETURN"] || norm == ["ENTER"]
                guard matchesKey else { return false }
                guard let ev = evidence else { return true }
                return [.editor, .screen, .target].contains(ev)
            }()
            let isSearchBoxText = action.kind == .text &&
                (["AXSearchField", "AXComboBox"].contains(old.ax.focusedRole) ||
                 ["AXSearchField", "AXComboBox"].contains(targetRole))
            let isLockedTextMutation = !pingPongLockedPoints.isEmpty &&
                action.kind == .text &&
                (evidence.map { ![.window, .title, .output].contains($0) } ?? true)
            if isEditorClearOrSubmitKey || isSearchBoxText || isLockedTextMutation ||
                (isEditorLocalMutation && !pingPongLockedPoints.isEmpty) {
                return
            }
            // Clear stale click trigger point so an older click A does not falsely trigger A<->B ping-pong after typing/keys.
            lastEffectiveInteractionPoint = nil
            lastAdvanceWasNonClick = true
            interactionStateRevision += 1
        }
    }
    func wouldRejectInBefore(_ action: Action, in frame: Observation) -> Bool {
        var probe = self
        return (try? probe.before(action, in: frame)) == nil
    }
    mutating func before(
        _ action: Action,
        in frame: Observation,
        isConditionalWait: Bool = false,
        now: ContinuousClock.Instant = .now
    ) throws {
        if action.kind == .wait && isConditionalWait {
            if let timeoutReason = conditionalWaitBudget.recordPoll(now: now) {
                throw DiveError(timeoutReason)
            }
            pendingConditionalWaitPollFromBefore = true
            previous = action
            previousWasConditionalWait = true
            same = 0
            consecutiveSameRun = 0
            lastPoint = nil
            lastEndPoint = nil
            previousPID = frame.pid
            return
        }
        pendingConditionalWaitPollFromBefore = false
        let p = try action.target(in: frame)
        let endP = action.endPoint?.global(in: frame.bounds)
        let near = p.flatMap { new in lastPoint.map { old in hypot(old.x-new.x,old.y-new.y) < 8 } } ?? false
        let nearEnd = endP.flatMap { new in lastEndPoint.map { old in hypot(old.x-new.x,old.y-new.y) < 8 } } ?? false
        let click = [Kind.click,.clickElement]
        let repeatClick = near && click.contains(action.kind) && previous.map { click.contains($0.kind) } == true
        let repeatWait = action.kind == .wait && !isConditionalWait && previous?.kind == .wait && !previousWasConditionalWait
        let repeatDrag: Bool = {
            if action.kind == .drag && previous?.kind == .drag {
                return near && nearEnd
            }
            if action.kind == .stroke, previous?.kind == .stroke,
               let curPts = action.points, let prevPts = previous?.points,
               curPts.count == prevPts.count, !curPts.isEmpty {
                return zip(curPts, prevPts).allSatisfy { aPt, bPt in
                    let ga = aPt.global(in: frame.bounds)
                    let gb = bPt.global(in: frame.bounds)
                    return hypot(ga.x - gb.x, ga.y - gb.y) < 8
                }
            }
            return false
        }()
        if previousPID == frame.pid && (action == previous || repeatClick || repeatDrag || repeatWait) {
            same += 1
            consecutiveSameRun += 1
        } else {
            same = 1
            consecutiveSameRun = 1
        }
        let repeatLimit = (action.kind == .scroll || Self.isRepeatableEditShortcut(action)) ? 10 : 4
        let maxRun = (action.kind == .scroll) ? FastBurstCycleDetector.productiveScrollCeiling : Self.maxConsecutiveSameRun
        let targetLabel = Self.hitLabel(for: action, in: frame)
        let isItemDelete = DestructiveGuard.isItemDeleteAction(action, focusedRole: frame.ax.focusedRole, targetLabel: targetLabel)
        if same >= repeatLimit || consecutiveSameRun > maxRun ||
           (same >= 2 && (action.kind == .text || action.keys?.contains("RETURN") == true || isItemDelete)) {
            throw DiveError(isItemDelete ? "检测到重复删除操作，已停下，避免连续误删。" : "检测到重复操作，已停下，避免重复输入或发送。")
        }
        previous=action
        previousWasConditionalWait = false
        lastPoint=p
        lastEndPoint=endP
        previousPID=frame.pid
    }
    @discardableResult
    mutating func recordShell(exitCode: Int) throws -> Bool {
        let succeeded = (exitCode == 0)
        lastClickWasCooldownTransient = false
        lastStepExemptedCooldown = false
        if succeeded {
            stagnantClicks.removeAll()
            pingPongLockedPoints.removeAll()
            probationaryReleasedSpots.removeAll()
            ineffective = 0
            conditionalWaitBudget.reset()
            pendingConditionalWaitPollFromBefore = false
            resetConsecutiveBlockedRepeats()
            lastEffectiveInteractionPoint = nil
            lastAdvanceWasNonClick = true
            interactionStateRevision += 1
        } else {
            ineffective += 1
            if ineffective >= 5 {
                throw DiveError("连续多次命令执行失败，已暂停。请检查命令或环境。")
            }
        }
        return succeeded
    }
    mutating func observed(
        _ old: Observation,
        _ next: Observation,
        action: Action,
        shellExitCode: Int? = nil,
        riskLevel: RiskLevel = .low,
        targetRole: String = "",
        targetLabel: String = "",
        hitFrame: CGRect? = nil,
        isWindowControlHit: Bool = false,
        isConditionalWait: Bool = false,
        axTargetDisabled: Bool = false,
        isEditorLocalMutation: Bool = false,
        isNavigationChromePrep: Bool = false,
        now: ContinuousClock.Instant = .now
    ) throws -> Bool {
        recordCompactFocusSnapshot(from: old)
        recordCompactFocusSnapshot(from: next)
        var changed: Bool
        var structuralChanged = false
        if action.kind == .shell, let shellExitCode {
            changed = (shellExitCode == 0)
            structuralChanged = changed
        } else {
            changed = old.pid != next.pid || old.windowID != next.windowID ||
                old.ax.focusedRole != next.ax.focusedRole || old.ax.focusedFrame != next.ax.focusedFrame ||
                old.ax.windowTitle != next.ax.windowTitle
            structuralChanged = changed
            if !changed, old.effectiveLimitedSharing || next.effectiveLimitedSharing {
                changed=old.ax.items.map(\.label) != next.ax.items.map(\.label)
                structuralChanged = changed
            } else if !changed,let target=try? action.target(in:old), [.click,.clickElement,.scroll].contains(action.kind) {
                let p=old.picture.patch(target,in:old.bounds)
                let n=next.picture.patch(target,in:next.bounds)
                let total=Core.change(old.picture.sample,next.picture.sample)
                let labelsChanged = old.ax.items.map(\.label) != next.ax.items.map(\.label)
                structuralChanged = labelsChanged
                changed = !Picture.samePatch(p,n,strict:false) || (total<0.055 && total>0.00012) ||
                    labelsChanged
            } else if !changed {
                if action.kind == .wait || action.kind == .inspect {
                    structuralChanged = old.ax.items.map(\.label) != next.ax.items.map(\.label)
                    changed = structuralChanged || Core.change(old.picture.sample,next.picture.sample)>0.00012
                } else {
                    changed=Core.change(old.picture.sample,next.picture.sample)>0.00012
                }
            }
        }
        if action.kind != .wait && changed {
            conditionalWaitBudget.reset()
            pendingConditionalWaitPollFromBefore = false
        }
        if action.effect {
            pendingConditionalWaitPollFromBefore = false
            resetConsecutiveBlockedRepeats()
            var cooldownTransientMiss = false
            if [.click,.clickElement].contains(action.kind) {
                actualClickCount += 1
            }
            if [.click,.clickElement].contains(action.kind), let point = try? action.target(in: old) {
                if changed {
                    lastClickWasCooldownTransient = false
                    lastStepExemptedCooldown = false
                    removeProbationarySpots(near: point, in: old)
                    if !isNavigationChromePrep {
                        releaseStagnantClicks(near: point, in: old)
                    }
                    recordSubstantiveStateAdvance(
                        after: action,
                        before: old,
                        point: point,
                        evidence: nil,
                        isWindowControlHit: isWindowControlHit,
                        targetRole: targetRole,
                        isEditorLocalMutation: isEditorLocalMutation,
                        isNavigationChromePrep: isNavigationChromePrep
                    )
                } else {
                    cooldownTransientMiss = recordClickNoChange(
                        at: point,
                        in: old,
                        action: action,
                        riskLevel: riskLevel,
                        targetRole: targetRole,
                        targetLabel: targetLabel,
                        hitFrame: hitFrame,
                        isWindowControlHit: isWindowControlHit,
                        axTargetDisabled: axTargetDisabled,
                        allowProbationaryRelock: true
                    )
                }
            } else {
                lastClickWasCooldownTransient = false
                lastStepExemptedCooldown = false
                if changed {
                    recordSubstantiveStateAdvance(
                        after: action,
                        before: old,
                        point: nil,
                        evidence: nil,
                        isWindowControlHit: false,
                        targetRole: targetRole,
                        isEditorLocalMutation: isEditorLocalMutation,
                        isNavigationChromePrep: isNavigationChromePrep
                    )
                }
            }
            let resetSameForClick = [.click, .clickElement].contains(action.kind) &&
                old.pid == next.pid &&
                !Self.isDeleteOrSendingClick(action, in: old, explicitLabel: targetLabel)
            if changed && ((action.kind == .scroll || action.kind == .stroke || Self.isRepeatableEditShortcut(action)) || resetSameForClick) {
                same = 0
            }
            if !cooldownTransientMiss {
                ineffective = changed ? 0 : ineffective + 1
            }
            let stagnantLimit = [.scroll, .drag, .stroke, .follow, .key, .shell].contains(action.kind) ? 5 : 3
            if ineffective >= stagnantLimit { throw DiveError("连续多步没有可见变化，已暂停。请检查当前窗口。") }
        } else if action.kind == .wait && isConditionalWait {
            lastStepExemptedCooldown = false
            let alreadyCounted = pendingConditionalWaitPollFromBefore
            pendingConditionalWaitPollFromBefore = false
            if !alreadyCounted {
                if let timeoutReason = conditionalWaitBudget.recordPoll(now: now) {
                    throw DiveError(timeoutReason)
                }
            } else if conditionalWaitBudget.elapsed(at: now) > conditionalWaitBudget.maxWallSeconds {
                let elapsedSec = max(1, Int(conditionalWaitBudget.elapsed(at: now).rounded()))
                throw DiveError("已持续等待观察 \(conditionalWaitBudget.polls) 次（约 \(elapsedSec) 秒），目标条件仍未出现，已暂停等待。请告知是否继续或更换操作。")
            }
        } else if action.kind == .wait || action.kind == .inspect {
            lastStepExemptedCooldown = false
            pendingConditionalWaitPollFromBefore = false
            let isPassiveWaitMotion = action.kind == .wait && !structuralChanged
            if changed {
                if !isPassiveWaitMotion {
                    same = 0
                    ineffective = 0
                }
            } else {
                ineffective += 1
                if ineffective >= 3 { throw DiveError("连续三步没有可见变化，已暂停。请检查当前窗口。") }
            }
        } else {
            lastClickWasCooldownTransient = false
            lastStepExemptedCooldown = false
        }
        return changed
    }
    mutating func accept(
        _ feedback: ActionFeedback,
        before old: Observation,
        action: Action,
        shellExitCode: Int? = nil,
        riskLevel: RiskLevel = .low,
        targetRole: String = "",
        targetLabel: String = "",
        hitFrame: CGRect? = nil,
        isWindowControlHit: Bool = false,
        isConditionalWait: Bool = false,
        axTargetDisabled: Bool = false,
        progressTier: ProgressTier = .substantive,
        isEditorLocalMutation: Bool = false,
        isNavigationChromePrep: Bool = false,
        now: ContinuousClock.Instant = .now
    ) throws -> Bool {
        recordCompactFocusSnapshot(from: old)
        recordCompactFocusSnapshot(from: feedback.frame)
        let changed: Bool = (action.kind == .shell && shellExitCode != nil) ? (shellExitCode == 0) : feedback.changed
        if action.kind != .wait && changed {
            conditionalWaitBudget.reset()
            pendingConditionalWaitPollFromBefore = false
        }
        if action.effect {
            pendingConditionalWaitPollFromBefore = false
            resetConsecutiveBlockedRepeats()
            var cooldownTransientMiss = false
            if [.click, .clickElement].contains(action.kind) {
                actualClickCount += 1
            }
            if [.click, .clickElement].contains(action.kind), let point = try? action.target(in: old) {
                if changed {
                    lastClickWasCooldownTransient = false
                    lastStepExemptedCooldown = false
                    removeProbationarySpots(near: point, in: old)
                    if progressTier == .substantive && !isNavigationChromePrep {
                        releaseStagnantClicks(near: point, in: old)
                        recordSubstantiveStateAdvance(
                            after: action,
                            before: old,
                            point: point,
                            evidence: feedback.evidence,
                            isWindowControlHit: isWindowControlHit,
                            progressTier: progressTier,
                            targetRole: targetRole,
                            isEditorLocalMutation: isEditorLocalMutation,
                            isNavigationChromePrep: isNavigationChromePrep
                        )
                    }
                } else {
                    cooldownTransientMiss = recordClickNoChange(
                        at: point,
                        in: old,
                        action: action,
                        riskLevel: riskLevel,
                        targetRole: targetRole,
                        targetLabel: targetLabel,
                        hitFrame: hitFrame,
                        isWindowControlHit: isWindowControlHit,
                        axTargetDisabled: axTargetDisabled,
                        allowProbationaryRelock: feedback.evidence != .loading
                    )
                }
            } else {
                lastClickWasCooldownTransient = false
                lastStepExemptedCooldown = false
                if changed && progressTier == .substantive {
                    recordSubstantiveStateAdvance(
                        after: action,
                        before: old,
                        point: nil,
                        evidence: feedback.evidence,
                        isWindowControlHit: false,
                        progressTier: progressTier,
                        targetRole: targetRole,
                        isEditorLocalMutation: isEditorLocalMutation,
                        isNavigationChromePrep: isNavigationChromePrep
                    )
                }
            }
            let resetSameForClick = [.click, .clickElement].contains(action.kind) &&
                (progressTier == .substantive || (progressTier == .controlOnly && !feedback.wasCompactPopoverToggle)) &&
                [.output, .content, .viewport, .editor, .title].contains(feedback.evidence) &&
                !Self.isDeleteOrSendingClick(action, in: old, explicitLabel: targetLabel)
            if changed && ((action.kind == .scroll || action.kind == .stroke || Self.isRepeatableEditShortcut(action)) || resetSameForClick) {
                same = 0
            }
            if !cooldownTransientMiss {
                ineffective = changed ? 0 : ineffective + 1
            }
            let stagnantLimit = [.scroll, .click, .clickElement, .drag, .stroke, .follow, .key, .shell].contains(action.kind) ? 5 : 3
            if ineffective >= stagnantLimit {
                throw DiveError("连续多步没有可见变化，已暂停。请检查当前窗口。")
            }
        } else if action.kind == .wait && isConditionalWait {
            lastStepExemptedCooldown = false
            let alreadyCounted = pendingConditionalWaitPollFromBefore
            pendingConditionalWaitPollFromBefore = false
            if !alreadyCounted {
                if let timeoutReason = conditionalWaitBudget.recordPoll(now: now) {
                    throw DiveError(timeoutReason)
                }
            } else if conditionalWaitBudget.elapsed(at: now) > conditionalWaitBudget.maxWallSeconds {
                let elapsedSec = max(1, Int(conditionalWaitBudget.elapsed(at: now).rounded()))
                throw DiveError("已持续等待观察 \(conditionalWaitBudget.polls) 次（约 \(elapsedSec) 秒），目标条件仍未出现，已暂停等待。请告知是否继续或更换操作。")
            }
        } else if action.kind == .wait || action.kind == .inspect {
            lastStepExemptedCooldown = false
            pendingConditionalWaitPollFromBefore = false
            let isPassiveAmbientMotion = feedback.evidence == .screen ||
                feedback.progressTier == .dispatchedOnly ||
                progressTier == .dispatchedOnly
            if changed {
                if !isPassiveAmbientMotion {
                    same = 0
                    ineffective = 0
                }
            } else {
                ineffective += 1
                if ineffective >= 3 {
                    throw DiveError("连续三步没有可见变化，已暂停。请检查当前窗口。")
                }
            }
        } else {
            lastClickWasCooldownTransient = false
            lastStepExemptedCooldown = false
        }
        return changed
    }
}

/// Single-use per-(attempt, step, observation) authorization fence:
/// guarantees a stale, cancelled, or replayed proposal can never dispatch input twice.
struct StepKey: Equatable, Sendable {
    let attempt: UUID
    let step: Int
    let token = UUID()
    let observedAt: Date
}

struct StepFence: Sendable {
    private enum Phase: Sendable { case idle, waiting, proposed, executing, completed }
    private var active: StepKey?
    private var authorized: Action?
    private var phase: Phase = .idle

    mutating func observe(attempt: UUID, step: Int, observedAt: Date) -> StepKey {
        let key = StepKey(attempt: attempt, step: step, observedAt: observedAt)
        active = key
        authorized = nil
        phase = .waiting
        return key
    }

    mutating func authorize(_ action: Action, for key: StepKey) throws {
        try Task.checkCancellation()
        guard phase == .waiting, active == key else { throw CancellationError() }
        authorized = action
        phase = .proposed
    }

    mutating func consume(for key: StepKey, action: Action) throws {
        try Task.checkCancellation()
        guard phase == .proposed, active == key, authorized != nil else { throw CancellationError() }
        authorized = action
        phase = .executing
    }

    mutating func finish(for key: StepKey) {
        guard phase == .executing, active == key else { return }
        phase = .completed
    }

    mutating func invalidate(_ attempt: UUID) {
        if active?.attempt == attempt {
            self = Self()
        }
    }
}

