import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import Security

/// Direct binding to BSD `flock(2)` because Darwin's `struct flock` shadows the C function in Swift.
@_silgen_name("flock")
private func updaterBsdFlock(_ fd: Int32, _ operation: Int32) -> Int32

// MARK: - Constants

enum AutoUpdaterConstants {
    static let schemaVersion: Int = 1
    static let bundleIdentifier: String = "com.aircue.mac"
    static let executableName: String = "AirCue"
    static let packageType: String = "APPL"
    static let appBundleName: String = "AirCue.app"

    static let maxManifestBytes: Int = 64 * 1024
    static let maxArchiveBytes: UInt64 = 250 * 1024 * 1024
    static let maxLocalReceiptBytes: Int = 64 * 1024
    static let maxRedirects: Int = 8

    static let manifestTimeoutSeconds: TimeInterval = 10.0
    static let archiveTimeoutSeconds: TimeInterval = 300.0
    static let initialBackgroundDelaySeconds: TimeInterval = 12.0
    static let periodicCheckIntervalSeconds: TimeInterval = 24 * 60 * 60
    static let idleRetryIntervalSeconds: TimeInterval = 60.0
    static let helperParentExitTimeoutSeconds: TimeInterval = 10.0
    static let bootHealthDurationSeconds: TimeInterval = 10.0
    static let bootHealthGraceSeconds: TimeInterval = 5.0
    static let earlyBootPresenceTimeoutSeconds: TimeInterval = 5.0

    static let quarantineAttribute: String = "com.apple.quarantine"
    static let helperFlag: String = "--apply-update-helper"
    static let helperStateFlag: String = "--state"
    static let postUpdateVerifyFlag: String = "--post-update-verify"

    static let defaultManifestURLs: [URL] = [
        URL(string: "https://github.com/YuyanYYt/AirCue/releases/latest/download/latest-mac.json")!
    ]

    static var hostArch: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }
}

// MARK: - SemanticVersion (SemVer 2.0.0)

struct SemanticVersion: Comparable, Codable, Sendable, Hashable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let preRelease: [String]
    let buildMetadata: String?

    init(major: Int, minor: Int, patch: Int, preRelease: [String] = [], buildMetadata: String? = nil) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.preRelease = preRelease
        self.buildMetadata = buildMetadata
    }

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Split build metadata (+...)
        let withoutBuild: String
        let buildMeta: String?
        if let plusIndex = trimmed.firstIndex(of: "+") {
            withoutBuild = String(trimmed[..<plusIndex])
            let meta = String(trimmed[trimmed.index(after: plusIndex)...])
            guard Self.isValidBuildMetadata(meta) else { return nil }
            buildMeta = meta
        } else {
            withoutBuild = trimmed
            buildMeta = nil
        }

        // Split pre-release (-...)
        let coreString: String
        let preIdentifiers: [String]
        if let hyphenIndex = withoutBuild.firstIndex(of: "-") {
            coreString = String(withoutBuild[..<hyphenIndex])
            let preString = String(withoutBuild[withoutBuild.index(after: hyphenIndex)...])
            guard let parsedPre = Self.parsePreRelease(preString) else { return nil }
            preIdentifiers = parsedPre
        } else {
            coreString = withoutBuild
            preIdentifiers = []
        }

        // Parse major.minor.patch strictly (no leading zeros except "0")
        let parts = coreString.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let maj = Self.parseStrictNonNegativeInt(String(parts[0])),
              let min = Self.parseStrictNonNegativeInt(String(parts[1])),
              let pat = Self.parseStrictNonNegativeInt(String(parts[2])) else {
            return nil
        }

        self.major = maj
        self.minor = min
        self.patch = pat
        self.preRelease = preIdentifiers
        self.buildMetadata = buildMeta
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = SemanticVersion(raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid SemVer 2.0.0 version string: \(raw)"
            )
        }
        self = parsed
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    var description: String {
        var out = "\(major).\(minor).\(patch)"
        if !preRelease.isEmpty {
            out += "-" + preRelease.joined(separator: ".")
        }
        if let buildMetadata, !buildMetadata.isEmpty {
            out += "+" + buildMetadata
        }
        return out
    }

    /// SemVer 2.0.0 §10: Build metadata MUST be ignored when determining version precedence.
    static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        lhs.major == rhs.major
            && lhs.minor == rhs.minor
            && lhs.patch == rhs.patch
            && lhs.preRelease == rhs.preRelease
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(major)
        hasher.combine(minor)
        hasher.combine(patch)
        hasher.combine(preRelease)
    }

    /// SemVer 2.0.0 §11: Release > pre-release; numeric pre-release identifiers < non-numeric identifiers.
    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        if lhs.preRelease.isEmpty && rhs.preRelease.isEmpty { return false }
        if lhs.preRelease.isEmpty { return false } // release > pre-release
        if rhs.preRelease.isEmpty { return true }  // pre-release < release

        let count = min(lhs.preRelease.count, rhs.preRelease.count)
        for idx in 0..<count {
            let a = lhs.preRelease[idx]
            let b = rhs.preRelease[idx]
            if a == b { continue }
            let aNum = Self.allASCIIDigits(a) ? UInt64(a) : nil
            let bNum = Self.allASCIIDigits(b) ? UInt64(b) : nil
            switch (aNum, bNum) {
            case let (na?, nb?):
                if na != nb { return na < nb }
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                return a < b
            }
        }
        return lhs.preRelease.count < rhs.preRelease.count
    }

    /// Parses macOS OS version strings such as "14", "14.0", or "14.5.1".
    static func parseOSVersion(_ raw: String) -> OperatingSystemVersion? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var nums: [Int] = []
        for part in parts {
            guard let n = parseStrictNonNegativeInt(String(part)) else { return nil }
            nums.append(n)
        }
        return OperatingSystemVersion(
            majorVersion: nums[0],
            minorVersion: nums.count > 1 ? nums[1] : 0,
            patchVersion: nums.count > 2 ? nums[2] : 0
        )
    }

    private static func parseStrictNonNegativeInt(_ str: String) -> Int? {
        guard !str.isEmpty, allASCIIDigits(str) else { return nil }
        if str.count > 1 && str.first == "0" { return nil }
        return Int(str)
    }

    private static func parsePreRelease(_ str: String) -> [String]? {
        guard !str.isEmpty else { return nil }
        let ids = str.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        for id in ids {
            guard !id.isEmpty, isValidSemVerIdentifier(id) else { return nil }
            if allASCIIDigits(id) && id.count > 1 && id.first == "0" {
                return nil
            }
        }
        return ids
    }

    private static func isValidBuildMetadata(_ str: String) -> Bool {
        guard !str.isEmpty else { return false }
        let ids = str.split(separator: ".", omittingEmptySubsequences: false)
        return ids.allSatisfy { !$0.isEmpty && isValidSemVerIdentifier(String($0)) }
    }

    private static func isValidSemVerIdentifier(_ str: String) -> Bool {
        str.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) // 0-9
                || (scalar.value >= 65 && scalar.value <= 90) // A-Z
                || (scalar.value >= 97 && scalar.value <= 122) // a-z
                || scalar == "-"
        }
    }

    private static func allASCIIDigits(_ str: String) -> Bool {
        !str.isEmpty && str.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }
}

// MARK: - Data Contracts & Manifest Schema

struct UpdateManifest: Codable, Sendable, Equatable {
    struct Artifact: Codable, Sendable, Equatable {
        let format: String
        let url: String
        let mirrorUrls: [String]
        let sha256: String
        let size: UInt64

        init(format: String, url: String, mirrorUrls: [String] = [], sha256: String, size: UInt64) {
            self.format = format
            self.url = url
            self.mirrorUrls = mirrorUrls
            self.sha256 = sha256
            self.size = size
        }

        private enum CodingKeys: String, CodingKey {
            case format, url, mirrorUrls, sha256, size
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            format = try container.decode(String.self, forKey: .format)
            url = try container.decode(String.self, forKey: .url)
            mirrorUrls = try container.decodeIfPresent([String].self, forKey: .mirrorUrls) ?? []
            sha256 = try container.decode(String.self, forKey: .sha256)
            size = try container.decode(UInt64.self, forKey: .size)
        }
    }

    struct Signing: Codable, Sendable, Equatable {
        let designatedRequirement: String
        let certSHA1: String
        let certSHA256: String
        let cdhash: String
        let cdhashes: [String: String]?

        init(
            designatedRequirement: String,
            certSHA1: String,
            certSHA256: String,
            cdhash: String,
            cdhashes: [String: String]? = nil
        ) {
            self.designatedRequirement = designatedRequirement
            self.certSHA1 = certSHA1
            self.certSHA256 = certSHA256
            self.cdhash = cdhash
            self.cdhashes = cdhashes
        }

        private enum CodingKeys: String, CodingKey {
            case designatedRequirement, certSHA1, certSHA256, cdhash, cdhashes
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            designatedRequirement = try container.decode(String.self, forKey: .designatedRequirement)
            certSHA1 = try container.decode(String.self, forKey: .certSHA1)
            certSHA256 = try container.decode(String.self, forKey: .certSHA256)
            cdhash = try container.decode(String.self, forKey: .cdhash)
            cdhashes = try container.decodeIfPresent([String: String].self, forKey: .cdhashes)
        }

        func expectedCDHash(for arch: String = AutoUpdaterConstants.hostArch) -> String {
            cdhashes?[arch] ?? cdhash
        }
    }

    let schemaVersion: Int
    let channel: String
    let bundleIdentifier: String
    let version: String
    let build: UInt64
    let minOS: String
    let arch: String
    let publishedAt: String
    let releaseNotes: String
    let artifact: Artifact
    let signing: Signing

    var semanticVersion: SemanticVersion? {
        SemanticVersion(version)
    }

    var allDownloadURLs: [URL] {
        var result: [URL] = []
        var seen: Set<String> = []
        for raw in [artifact.url] + artifact.mirrorUrls {
            guard let url = Self.validatedHTTPSURL(raw), !seen.contains(url.absoluteString) else { continue }
            seen.insert(url.absoluteString)
            result.append(url)
        }
        return result
    }

    func validate(
        expectedBundleID: String = AutoUpdaterConstants.bundleIdentifier,
        expectedArch: String = AutoUpdaterConstants.hostArch
    ) throws {
        guard schemaVersion == AutoUpdaterConstants.schemaVersion else {
            throw AutoUpdaterError.invalidManifest("不支持的更新清单版本：\(schemaVersion)")
        }
        guard channel == "stable" || channel == "beta" else {
            throw AutoUpdaterError.invalidManifest("不支持的更新通道：\(channel)")
        }
        guard bundleIdentifier == expectedBundleID else {
            throw AutoUpdaterError.invalidManifest("更新清单应用标识不匹配：\(bundleIdentifier)")
        }
        guard SemanticVersion(version) != nil else {
            throw AutoUpdaterError.invalidManifest("更新清单版本号格式无效：\(version)")
        }
        guard build > 0 else {
            throw AutoUpdaterError.invalidManifest("更新清单构建号无效")
        }
        guard SemanticVersion.parseOSVersion(minOS) != nil else {
            throw AutoUpdaterError.invalidManifest("更新清单最低系统版本格式无效：\(minOS)")
        }
        guard arch == "arm64" || arch == "x86_64" || arch == "universal" else {
            throw AutoUpdaterError.invalidManifest("更新清单架构字段无效：\(arch)")
        }
        guard arch == "universal" || arch == expectedArch else {
            throw AutoUpdaterError.invalidManifest("更新包架构（\(arch)）与当前设备（\(expectedArch)）不兼容")
        }
        guard !publishedAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AutoUpdaterError.invalidManifest("更新清单缺少发布时间")
        }
        guard artifact.format == "zip" else {
            throw AutoUpdaterError.invalidManifest("仅支持 zip 更新包格式")
        }
        guard Self.validatedHTTPSURL(artifact.url) != nil else {
            throw AutoUpdaterError.invalidManifest("主下载地址必须使用有效的 HTTPS 地址")
        }
        for mirror in artifact.mirrorUrls {
            guard Self.validatedHTTPSURL(mirror) != nil else {
                throw AutoUpdaterError.invalidManifest("镜像下载地址必须使用有效的 HTTPS 地址")
            }
        }
        guard artifact.size > 0 else {
            throw AutoUpdaterError.invalidManifest("更新包大小无效")
        }
        guard artifact.size <= AutoUpdaterConstants.maxArchiveBytes else {
            throw AutoUpdaterError.archiveTooLarge
        }
        guard UpdateVerifier.hexToData(artifact.sha256)?.count == 32 else {
            throw AutoUpdaterError.invalidManifest("更新包 SHA-256 摘要格式无效")
        }
        guard !signing.designatedRequirement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AutoUpdaterError.invalidManifest("更新清单缺少签名指定要求")
        }
        guard UpdateVerifier.hexToData(signing.certSHA1)?.count == 20 else {
            throw AutoUpdaterError.invalidManifest("更新清单证书 SHA-1 指纹格式无效")
        }
        guard UpdateVerifier.hexToData(signing.certSHA256)?.count == 32 else {
            throw AutoUpdaterError.invalidManifest("更新清单证书 SHA-256 指纹格式无效")
        }
        guard let cdhashBytes = UpdateVerifier.hexToData(signing.cdhash), cdhashBytes.count >= 20 else {
            throw AutoUpdaterError.invalidManifest("更新清单 CDHash 格式无效")
        }
        if let sliceHashes = signing.cdhashes {
            for (slice, hashHex) in sliceHashes {
                guard slice == "arm64" || slice == "x86_64" else {
                    throw AutoUpdaterError.invalidManifest("更新清单包含无效架构切片：\(slice)")
                }
                guard let bytes = UpdateVerifier.hexToData(hashHex), bytes.count >= 20 else {
                    throw AutoUpdaterError.invalidManifest("更新清单切片 \(slice) 的 CDHash 格式无效")
                }
            }
            if arch == "universal" {
                guard sliceHashes["arm64"] != nil && sliceHashes["x86_64"] != nil else {
                    throw AutoUpdaterError.invalidManifest("universal 清单的 cdhashes 必须包含 arm64 与 x86_64")
                }
            }
        }
    }

    static func validatedHTTPSURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            return nil
        }
        return url
    }
}

struct StagedUpdate: Codable, Sendable, Equatable {
    let manifest: UpdateManifest
    let stageDirectoryPath: String
    let stagedAppPath: String
    let candidateVersion: String
    let candidateBuild: UInt64
    let candidateCDHash: String
    let candidateLeafCertSHA256: String
    let candidateDesignatedRequirement: String
    let verifiedAt: Date
}

enum AutoUpdaterEligibility: Equatable, Sendable {
    case enabled
    case disabled(reason: String)

    var isEnabled: Bool {
        if case .enabled = self { return true }
        return false
    }

    var disabledReason: String? {
        if case .disabled(let reason) = self { return reason }
        return nil
    }
}

enum AutoUpdaterState: Equatable, Sendable {
    case disabled(String)
    case idle
    case checking
    case upToDate
    case available(UpdateManifest)
    case downloading(version: String, progress: Double)
    case verifying(version: String)
    case readyToInstall(StagedUpdate)
    case rolledBackNotice(String)
    case failed(String)
}

enum RunningSigningStatus: Equatable, Sendable {
    case signed(designatedRequirement: String, leafCertSHA256: String)
    case unsigned
    case adHoc
    case invalid(String)
}

struct BundleSigningInfo: Equatable, Sendable {
    let identifier: String
    let designatedRequirement: String
    let leafCertSHA256: String
    let cdhash: String
    let isAdHoc: Bool
}

enum AutoUpdaterError: LocalizedError, Equatable, Sendable {
    case disabled(String)
    case invalidURL(String)
    case insecureRedirect(String)
    case networkFailure(String)
    case manifestTooLarge
    case invalidManifest(String)
    case archiveTooLarge
    case sizeMismatch(expected: UInt64, actual: UInt64)
    case sha256Mismatch
    case extractionFailed(String)
    case bundleHygieneFailed(String)
    case invalidCandidatePlist(String)
    case unsupportedOS(required: String)
    case notAnUpgrade(runningBuild: UInt64, candidateBuild: UInt64)
    case blacklistedBuild(UInt64)
    case unsignedOrAdHoc(String)
    case codeSignatureMismatch(String)
    case certificatePinMismatch
    case quarantineRemovalFailed(String)
    case storageFailure(String)
    case helperSpawnFailed(String)
    case targetNotWritable(targetPath: String, stagedPath: String)
    case rollbackTriggered(String)

    var errorDescription: String? {
        switch self {
        case .disabled(let reason): return reason
        case .invalidURL(let detail): return "更新地址无效：\(detail)"
        case .insecureRedirect(let detail): return "已阻止不安全的重定向：\(detail)"
        case .networkFailure(let detail): return "检查或下载更新失败：\(detail)"
        case .manifestTooLarge: return "更新清单超出安全体积限制。"
        case .invalidManifest(let detail): return "更新清单校验失败：\(detail)"
        case .archiveTooLarge: return "更新包超出安全体积限制。"
        case .sizeMismatch(let expected, let actual): return "更新包体积不匹配（预期 \(expected) 字节，实际 \(actual) 字节）。"
        case .sha256Mismatch: return "更新包 SHA-256 校验失败，已丢弃下载内容。"
        case .extractionFailed(let detail): return "解压更新包失败：\(detail)"
        case .bundleHygieneFailed(let detail): return "更新包结构安全检查未通过：\(detail)"
        case .invalidCandidatePlist(let detail): return "新版本信息校验未通过：\(detail)"
        case .unsupportedOS(let required): return "新版本需要 macOS \(required) 或更高版本。"
        case .notAnUpgrade(let runningBuild, let candidateBuild):
            return "拒绝降级或重复安装（当前构建 \(runningBuild)，候选构建 \(candidateBuild)）。"
        case .blacklistedBuild(let build): return "构建 \(build) 曾发生启动异常并已自动拦截。"
        case .unsignedOrAdHoc(let detail): return "签名状态不满足安全要求：\(detail)"
        case .codeSignatureMismatch(let detail): return "代码签名双向校验未通过：\(detail)"
        case .certificatePinMismatch: return "新版本签名证书与当前应用不一致，已拒绝安装。"
        case .quarantineRemovalFailed(let detail): return "清理已校验更新包隔离属性失败：\(detail)"
        case .storageFailure(let detail): return "更新缓存目录不可用：\(detail)"
        case .helperSpawnFailed(let detail): return "无法启动更新安装程序：\(detail)"
        case .targetNotWritable:
            return "目标目录无写入权限，已在访达中打开已校验的新版本，请手动替换到应用程序文件夹。"
        case .rollbackTriggered(let message): return message
        }
    }
}

// MARK: - Persistence Records

struct ManifestCacheRecord: Codable, Sendable, Equatable {
    let url: String
    let etag: String?
    let fetchedAt: Date
    let manifest: UpdateManifest
}

struct FailedBuildRecord: Codable, Sendable, Equatable {
    let build: UInt64
    let cdhash: String
    let version: String
    let reason: String
    let recordedAt: Date
}

struct RollbackNoticeRecord: Codable, Sendable, Equatable {
    let message: String
    let failedVersion: String
    let failedBuild: UInt64
    let restoredVersion: String
    let restoredBuild: UInt64
    let recordedAt: Date
}

struct BootReceiptRecord: Codable, Sendable, Equatable {
    let build: UInt64
    let version: String
    let token: String
    let pid: Int32
    let recordedAt: Date
}

struct HelperApplyState: Codable, Sendable, Equatable {
    let parentPID: Int32
    let targetAppPath: String
    let stagedAppPath: String
    let stageDirectoryPath: String
    let updatesDirectoryPath: String
    let expectedLeafCertSHA256: String
    let expectedDesignatedRequirement: String
    let previousVersion: String
    let previousBuild: UInt64
    let candidateVersion: String
    let candidateBuild: UInt64
    let candidateCDHash: String
    let verifyToken: String
    let parentExitTimeoutSeconds: Double
    let bootHealthTimeoutSeconds: Double
}

// MARK: - Strict Isolation & Dev-Safety Hard-Block

enum AutoUpdaterIsolation {
    static let forbiddenPathSegments: [String] = [
        "/AppTranslocation/",
        "/.build/",
        "/DerivedData/",
        "/Xcode/",
        "/dist/",
        "/private/var/folders/",
        "/var/folders/"
    ]

    static let repoAncestorMarkers: [String] = [
        ".git",
        "build.sh",
        "Package.swift",
        ".env.aircue-signing"
    ]

    static let exactBlockedCLIFlags: Set<String> = [
        "--apply-update-helper",
        "--self-test",
        "--run-voice-goal",
        "--render-ui-previews",
        "--status",
        "--configure-stdin"
    ]

    static let prefixBlockedCLIFlags: [String] = [
        "--probe-",
        "--chatgpt-"
    ]

    static var defaultIsIsolatedBuild: Bool {
        #if AIRCUE_ISOLATED
        return true
        #else
        return false
        #endif
    }

    static var defaultIsDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// Resolves the longest existing prefix using `realpath(3)` and appends any remaining components.
    /// Ensures symlinked bundles resolve to their true physical path while remaining deterministic
    /// for synthetic test paths that may not exist on disk.
    static func canonicalizePath(_ rawPath: String) -> String {
        guard !rawPath.isEmpty else { return "" }
        if let resolved = Darwin.realpath(rawPath, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL
        var current = standardized
        var trailing: [String] = []
        while current.path != "/" && !current.path.isEmpty {
            if let resolved = Darwin.realpath(current.path, nil) {
                defer { free(resolved) }
                var base = URL(fileURLWithPath: String(cString: resolved))
                for component in trailing.reversed() {
                    base.appendPathComponent(component)
                }
                return base.standardizedFileURL.path
            }
            trailing.append(current.lastPathComponent)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return standardized.path
    }

    static func defaultEntryExists(at path: String) -> Bool {
        var st = stat()
        return Darwin.lstat(path, &st) == 0
    }

    static func defaultIsReadOnlyVolume(at path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else {
            // Fail closed if mount status cannot be determined.
            return true
        }
        return (fs.f_flags & UInt32(MNT_RDONLY)) != 0
    }

    /// Pure, DI-testable eligibility evaluation enforcing all 8 isolation and dev-safety gates.
    static func evaluate(
        isIsolatedBuild: Bool = defaultIsIsolatedBuild,
        isDebugBuild: Bool = defaultIsDebugBuild,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        bundlePath: String = Bundle.main.bundlePath,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowedInstallRoots: [String]? = nil,
        runningSigningStatus: RunningSigningStatus? = nil,
        entryExists: (String) -> Bool = defaultEntryExists,
        isReadOnlyVolume: (String) -> Bool = defaultIsReadOnlyVolume,
        pathResolver: (String) -> String = canonicalizePath
    ) -> AutoUpdaterEligibility {
        // Gate 8: CLI/test flags or XCTest environment (check first to guarantee 0 side effects in CLI/tests).
        if environment["XCTestConfigurationFilePath"] != nil {
            return .disabled(reason: "测试环境下已禁用自动更新")
        }
        for arg in arguments.dropFirst() {
            if exactBlockedCLIFlags.contains(arg) {
                return .disabled(reason: "命令行或自测模式下已禁用自动更新")
            }
            for exact in exactBlockedCLIFlags where arg.hasPrefix(exact + "=") {
                return .disabled(reason: "命令行或自测模式下已禁用自动更新")
            }
            for prefix in prefixBlockedCLIFlags where arg.hasPrefix(prefix) {
                return .disabled(reason: "命令行或诊断模式下已禁用自动更新")
            }
        }

        // Gate 1: Isolated or Debug build.
        if isIsolatedBuild {
            return .disabled(reason: "独立测试版已禁用自动更新")
        }
        if isDebugBuild {
            return .disabled(reason: "调试构建已禁用自动更新")
        }

        // Gate 2: Bundle identifier must match production AirCue.
        guard bundleIdentifier == AutoUpdaterConstants.bundleIdentifier else {
            return .disabled(reason: "非正式应用标识，已禁用自动更新")
        }

        // Resolve canonical bundle path once.
        let resolvedBundlePath = pathResolver(bundlePath)
        guard !resolvedBundlePath.isEmpty, resolvedBundlePath.hasSuffix(".app") else {
            return .disabled(reason: "非标准应用包路径，已禁用自动更新")
        }

        // Gate 4: Reject forbidden translocation / build / dist / temp directories.
        for segment in forbiddenPathSegments where resolvedBundlePath.contains(segment) {
            return .disabled(reason: "当前运行目录不支持自动更新")
        }

        // Gate 5: Inspect up to 4 ancestor directories for repository / signing workspace markers.
        // Skip `.git` strictly at the user's home directory (dotfiles repo), while always checking
        // build.sh, Package.swift, and .env.aircue-signing at every ancestor level.
        let canonicalHome = pathResolver(homeDirectory)
        var ancestor = URL(fileURLWithPath: resolvedBundlePath).deletingLastPathComponent()
        for _ in 0..<4 {
            let ancestorPath = ancestor.path
            if ancestorPath.isEmpty { break }
            for marker in repoAncestorMarkers {
                if marker == ".git" && ancestorPath == canonicalHome {
                    continue
                }
                let candidateMarkerPath = ancestor.appendingPathComponent(marker).path
                if entryExists(candidateMarkerPath) {
                    return .disabled(reason: "开发工作区内的应用已禁用自动更新")
                }
            }
            if ancestorPath == "/" { break }
            let next = ancestor.deletingLastPathComponent()
            if next.path == ancestorPath { break }
            ancestor = next
        }

        // Gate 6: Allowlisted install paths (/Applications/AirCue.app or ~/Applications/AirCue.app,
        // or explicit test-only allowedInstallRoots).
        let roots: [String]
        if let explicitRoots = allowedInstallRoots {
            roots = explicitRoots
        } else {
            let userApps = URL(fileURLWithPath: homeDirectory, isDirectory: true)
                .appendingPathComponent("Applications", isDirectory: true).path
            roots = ["/Applications", userApps]
        }
        let allowedBundlePaths = Set(roots.map { root -> String in
            let canonicalRoot = pathResolver(root)
            return URL(fileURLWithPath: canonicalRoot, isDirectory: true)
                .appendingPathComponent(AutoUpdaterConstants.appBundleName, isDirectory: false).path
        })
        guard allowedBundlePaths.contains(resolvedBundlePath) else {
            return .disabled(reason: "请将 AirCue 移至“应用程序”目录后再启用自动更新")
        }

        // Gate 7: Underlying volume must be writable (reject read-only mounted DMG / volumes).
        if isReadOnlyVolume(resolvedBundlePath) {
            return .disabled(reason: "当前所在磁盘为只读卷，已禁用自动更新")
        }

        // Gate 3: Running binary must be stably signed (not unsigned, not ad-hoc).
        let signing = runningSigningStatus ?? UpdateVerifier.inspectRunningAppSigning()
        switch signing {
        case .signed:
            return .enabled
        case .unsigned, .adHoc, .invalid:
            return .disabled(reason: "当前应用未签名或为临时签名，已禁用自动更新")
        }
    }
}

// MARK: - Secure Local Storage (0700 dirs / 0600 files / O_NOFOLLOW)

struct UpdateStorage: Sendable {
    let updatesDirectory: URL

    init(updatesDirectory: URL? = nil) {
        if let updatesDirectory {
            self.updatesDirectory = updatesDirectory
        } else {
            self.updatesDirectory = LocalFiles.defaultDirectory
                .appendingPathComponent("Updates", isDirectory: true)
        }
    }

    var manifestCacheURL: URL { updatesDirectory.appendingPathComponent("manifest-cache.json") }
    var failedBuildsURL: URL { updatesDirectory.appendingPathComponent("failedBuilds.json") }
    var updaterLockURL: URL { updatesDirectory.appendingPathComponent("updater.lock") }
    var rollbackNoticeURL: URL { updatesDirectory.appendingPathComponent("rollbackNotice.json") }
    var rollbackDirectoryURL: URL { updatesDirectory.appendingPathComponent("rollback", isDirectory: true) }
    var rollbackAppURL: URL { rollbackDirectoryURL.appendingPathComponent("AirCue-prev.app", isDirectory: true) }
    var helperLogURL: URL { updatesDirectory.appendingPathComponent("helper.log") }

    func bootStartedURL(build: UInt64) -> URL {
        updatesDirectory.appendingPathComponent("bootStarted.\(build).json")
    }

    func bootHealthyURL(build: UInt64) -> URL {
        updatesDirectory.appendingPathComponent("bootHealthy.\(build).json")
    }

    func cleanQuitURL(build: UInt64) -> URL {
        updatesDirectory.appendingPathComponent("cleanQuit.\(build).json")
    }

    func helperStateURL(id: String) -> URL {
        updatesDirectory.appendingPathComponent("helper-state-\(id).json")
    }

    func createStageDirectory() throws -> URL {
        try Self.ensureSecureDirectory(updatesDirectory)
        let dir = updatesDirectory.appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)
        try Self.ensureSecureDirectory(dir)
        return dir
    }

    static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        return Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    static func ensureSecureDirectory(_ url: URL) throws {
        let path = url.path
        let parent = url.deletingLastPathComponent()
        if parent.path != path && parent.path != "/" {
            guard !isSymlink(parent.path) else {
                throw AutoUpdaterError.storageFailure("父目录为符号链接，拒绝写入。")
            }
        }

        var st = stat()
        if Darwin.lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw AutoUpdaterError.storageFailure("目录路径存在非目录或符号链接：\(url.lastPathComponent)")
            }
            guard st.st_uid == Darwin.geteuid() else {
                throw AutoUpdaterError.storageFailure("目录所有者与当前用户不匹配：\(url.lastPathComponent)")
            }
            _ = Darwin.chmod(path, 0o700)
            return
        }

        if parent.path != path && parent.path != "/" {
            var parentStat = stat()
            if Darwin.lstat(parent.path, &parentStat) != 0 {
                try FileManager.default.createDirectory(
                    at: parent,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } else if (parentStat.st_mode & S_IFMT) == S_IFLNK {
                throw AutoUpdaterError.storageFailure("父目录为符号链接，拒绝写入。")
            }
        }

        guard Darwin.mkdir(path, 0o700) == 0 || errno == EEXIST else {
            throw AutoUpdaterError.storageFailure("无法创建目录（errno \(errno)）")
        }
        guard Darwin.lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == Darwin.geteuid() else {
            throw AutoUpdaterError.storageFailure("目录创建后安全校验失败。")
        }
        _ = Darwin.chmod(path, 0o700)
    }

    static func writePrivateFile(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try ensureSecureDirectory(parent)
        guard !isSymlink(url.path) else {
            throw AutoUpdaterError.storageFailure("拒绝覆盖符号链接文件。")
        }

        let tmpURL = parent.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw AutoUpdaterError.storageFailure("无法创建临时文件（errno \(errno)）")
        }

        var closed = false
        defer {
            if !closed { _ = Darwin.close(fd) }
        }

        do {
            _ = Darwin.fchmod(fd, 0o600)
            try writeAll(data, to: fd)
            _ = Darwin.fsync(fd)
            _ = Darwin.close(fd)
            closed = true
            guard !isSymlink(url.path) else {
                _ = Darwin.unlink(tmpURL.path)
                throw AutoUpdaterError.storageFailure("目标路径变为符号链接，已取消写入。")
            }
            guard Darwin.rename(tmpURL.path, url.path) == 0 else {
                let err = errno
                _ = Darwin.unlink(tmpURL.path)
                throw AutoUpdaterError.storageFailure("原子写入文件失败（errno \(err)）")
            }
        } catch {
            _ = Darwin.unlink(tmpURL.path)
            throw error
        }
    }

    static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw AutoUpdaterError.storageFailure("写入文件失败（errno \(errno)）")
                }
                offset += written
            }
        }
    }

    static func readPrivateFile(at url: URL, maxBytes: Int = AutoUpdaterConstants.maxLocalReceiptBytes) throws -> Data? {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            if errno == ENOENT { return nil }
            throw AutoUpdaterError.storageFailure("读取文件元信息失败（errno \(errno)）")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.geteuid(),
              st.st_size >= 0,
              Int(st.st_size) <= maxBytes else {
            return nil
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw AutoUpdaterError.storageFailure("读取文件失败（errno \(errno)）")
            }
            if count == 0 { break }
            guard data.count + count <= maxBytes else {
                throw AutoUpdaterError.storageFailure("本地状态文件体积异常。")
            }
            data.append(buffer, count: count)
        }
        return data
    }

    func loadManifestCache() -> ManifestCacheRecord? {
        guard let data = try? Self.readPrivateFile(at: manifestCacheURL, maxBytes: AutoUpdaterConstants.maxManifestBytes * 2) else {
            return nil
        }
        return try? Self.makeDecoder().decode(ManifestCacheRecord.self, from: data)
    }

    func saveManifestCache(_ record: ManifestCacheRecord) throws {
        let data = try Self.makeEncoder().encode(record)
        try Self.writePrivateFile(data, to: manifestCacheURL)
    }

    func loadFailedBuilds() -> [FailedBuildRecord] {
        guard let data = try? Self.readPrivateFile(at: failedBuildsURL, maxBytes: AutoUpdaterConstants.maxLocalReceiptBytes) else {
            return []
        }
        return (try? Self.makeDecoder().decode([FailedBuildRecord].self, from: data)) ?? []
    }

    func recordFailedBuild(_ record: FailedBuildRecord) throws {
        var existing = loadFailedBuilds()
        existing.removeAll { existingItem in
            existingItem.build == record.build && existingItem.cdhash.lowercased() == record.cdhash.lowercased()
        }
        existing.append(record)
        if existing.count > 64 {
            existing = Array(existing.suffix(64))
        }
        let data = try Self.makeEncoder().encode(existing)
        try Self.writePrivateFile(data, to: failedBuildsURL)
    }

    static func isBuildBlacklisted(
        build: UInt64,
        cdhash: String?,
        in failedBuilds: [FailedBuildRecord]
    ) -> Bool {
        let normalizedHash = cdhash?.lowercased()
        return failedBuilds.contains { entry in
            if entry.build == build {
                return true
            }
            if let normalizedHash, !normalizedHash.isEmpty,
               !entry.cdhash.isEmpty,
               entry.cdhash.lowercased() == normalizedHash {
                return true
            }
            return false
        }
    }

    func writeRollbackNotice(_ notice: RollbackNoticeRecord) throws {
        let data = try Self.makeEncoder().encode(notice)
        try Self.writePrivateFile(data, to: rollbackNoticeURL)
    }

    func loadAndConsumeRollbackNotice() -> RollbackNoticeRecord? {
        guard let data = try? Self.readPrivateFile(at: rollbackNoticeURL, maxBytes: AutoUpdaterConstants.maxLocalReceiptBytes),
              let notice = try? Self.makeDecoder().decode(RollbackNoticeRecord.self, from: data) else {
            return nil
        }
        _ = Darwin.unlink(rollbackNoticeURL.path)
        return notice
    }

    func writeReceipt(_ receipt: BootReceiptRecord, to url: URL) throws {
        let data = try Self.makeEncoder().encode(receipt)
        try Self.writePrivateFile(data, to: url)
    }

    func readReceipt(at url: URL) -> BootReceiptRecord? {
        guard let data = try? Self.readPrivateFile(at: url, maxBytes: 8 * 1024) else {
            return nil
        }
        return try? Self.makeDecoder().decode(BootReceiptRecord.self, from: data)
    }

    func cleanupAbandonedStageDirectories(keeping keepStagePath: String? = nil) {
        let keepResolved = keepStagePath.map(AutoUpdaterIsolation.canonicalizePath)
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: updatesDirectory.path) else {
            return
        }
        for name in items where name.hasPrefix("stage-") {
            let fullURL = updatesDirectory.appendingPathComponent(name)
            let resolved = AutoUpdaterIsolation.canonicalizePath(fullURL.path)
            if let keepResolved, resolved == keepResolved { continue }
            var st = stat()
            if Darwin.lstat(fullURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == Darwin.geteuid() {
                try? FileManager.default.removeItem(at: fullURL)
            }
        }
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - HTTPS Transport, ETag Cache & Mirror Failover

protocol UpdateTransport: Sendable {
    func fetchManifest(urls: [URL], storage: UpdateStorage) async throws -> UpdateManifest
    func downloadArchive(
        manifest: UpdateManifest,
        destinationZipURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws
}

private final class HTTPSManifestSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var redirectCount = 0
    private var statusCode: Int = 0
    private var etag: String?
    private var buffer = Data()
    private var failure: AutoUpdaterError?
    private var cancelledByTask = false
    private var completed = false
    private var completedResult: Result<(Int, String?, Data), Error>?
    private var continuation: CheckedContinuation<(Int, String?, Data), Error>?

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
        super.init()
    }

    func start(_ task: URLSessionTask, continuation cont: CheckedContinuation<(Int, String?, Data), Error>) {
        lock.lock()
        if let prev = completedResult {
            completedResult = nil
            lock.unlock()
            task.cancel()
            cont.resume(with: prev)
            return
        }
        if cancelledByTask || completed {
            lock.unlock()
            task.cancel()
            cont.resume(throwing: CancellationError())
            return
        }
        continuation = cont
        lock.unlock()
        task.resume()
    }

    func markCancelledByTask() {
        lock.lock()
        cancelledByTask = true
        lock.unlock()
    }

    private func recordFailure(_ error: AutoUpdaterError, task: URLSessionTask) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
        task.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        redirectCount += 1
        let count = redirectCount
        lock.unlock()

        guard count <= AutoUpdaterConstants.maxRedirects else {
            recordFailure(.networkFailure("重定向次数过多"), task: task)
            completionHandler(nil)
            return
        }
        guard let newURL = request.url,
              newURL.scheme?.lowercased() == "https",
              let newHost = newURL.host, !newHost.isEmpty else {
            recordFailure(.insecureRedirect(request.url?.absoluteString ?? "non-https"), task: task)
            completionHandler(nil)
            return
        }
        var sanitized = request
        if let oldHost = task.currentRequest?.url?.host, oldHost.lowercased() != newHost.lowercased() {
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        }
        completionHandler(sanitized)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            recordFailure(.networkFailure("非 HTTP 响应"), task: dataTask)
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > 0 && http.expectedContentLength > Int64(maxBytes) {
            recordFailure(.manifestTooLarge, task: dataTask)
            completionHandler(.cancel)
            return
        }
        lock.lock()
        statusCode = http.statusCode
        etag = http.value(forHTTPHeaderField: "ETag")
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if buffer.count + data.count > maxBytes {
            if failure == nil { failure = .manifestTooLarge }
            lock.unlock()
            dataTask.cancel()
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        completed = true
        let cont = continuation
        continuation = nil
        let result: Result<(Int, String?, Data), Error>
        if let customErr = failure {
            result = .failure(customErr)
        } else if cancelledByTask || (error as? URLError)?.code == .cancelled {
            result = .failure(CancellationError())
        } else if let error {
            result = .failure(AutoUpdaterError.networkFailure(error.localizedDescription))
        } else {
            result = .success((statusCode, etag, buffer))
        }
        if cont == nil {
            completedResult = result
        }
        lock.unlock()

        if let cont {
            cont.resume(with: result)
        }
    }
}

private final class HTTPSArchiveDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let expectedSize: UInt64
    private let expectedSHA256: Data
    private let onProgress: @Sendable (Double) -> Void
    private var fd: Int32
    private var redirectCount = 0
    private var bytesWritten: UInt64 = 0
    private var hasher = SHA256()
    private var lastReportedProgress: Double = -1.0
    private var failure: AutoUpdaterError?
    private var cancelledByTask = false
    private var completed = false
    private var completedResult: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?

    init(
        fd: Int32,
        expectedSize: UInt64,
        expectedSHA256: Data,
        onProgress: @escaping @Sendable (Double) -> Void
    ) {
        self.fd = fd
        self.expectedSize = expectedSize
        self.expectedSHA256 = expectedSHA256
        self.onProgress = onProgress
        super.init()
    }

    deinit {
        closeFileDescriptorIfNeeded()
    }

    func start(_ task: URLSessionTask, continuation cont: CheckedContinuation<Void, Error>) {
        lock.lock()
        if let prev = completedResult {
            completedResult = nil
            closeFileDescriptorIfNeeded()
            lock.unlock()
            task.cancel()
            if case .success = prev {
                onProgress(1.0)
            }
            cont.resume(with: prev)
            return
        }
        if cancelledByTask || completed {
            closeFileDescriptorIfNeeded()
            lock.unlock()
            task.cancel()
            cont.resume(throwing: CancellationError())
            return
        }
        continuation = cont
        lock.unlock()
        task.resume()
    }

    func markCancelledByTask() {
        lock.lock()
        cancelledByTask = true
        lock.unlock()
    }

    private func closeFileDescriptorIfNeeded() {
        if fd >= 0 {
            _ = Darwin.close(fd)
            fd = -1
        }
    }

    private func fail(_ error: AutoUpdaterError, task: URLSessionTask) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
        task.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        redirectCount += 1
        let count = redirectCount
        lock.unlock()

        guard count <= AutoUpdaterConstants.maxRedirects else {
            fail(.networkFailure("下载重定向次数过多"), task: task)
            completionHandler(nil)
            return
        }
        guard let newURL = request.url,
              newURL.scheme?.lowercased() == "https",
              let newHost = newURL.host, !newHost.isEmpty else {
            fail(.insecureRedirect(request.url?.absoluteString ?? "non-https"), task: task)
            completionHandler(nil)
            return
        }
        var sanitized = request
        if let oldHost = task.currentRequest?.url?.host, oldHost.lowercased() != newHost.lowercased() {
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        }
        completionHandler(sanitized)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            fail(.networkFailure("下载响应无效"), task: dataTask)
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 200 else {
            fail(.networkFailure("HTTP \(http.statusCode)"), task: dataTask)
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > 0 {
            let announced = UInt64(http.expectedContentLength)
            if announced > AutoUpdaterConstants.maxArchiveBytes {
                fail(.archiveTooLarge, task: dataTask)
                completionHandler(.cancel)
                return
            }
            if announced != expectedSize {
                fail(.sizeMismatch(expected: expectedSize, actual: announced), task: dataTask)
                completionHandler(.cancel)
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard failure == nil, fd >= 0 else {
            lock.unlock()
            return
        }
        let nextCount = bytesWritten + UInt64(data.count)
        if nextCount > AutoUpdaterConstants.maxArchiveBytes {
            failure = .archiveTooLarge
            lock.unlock()
            dataTask.cancel()
            return
        }
        if nextCount > expectedSize {
            failure = .sizeMismatch(expected: expectedSize, actual: nextCount)
            lock.unlock()
            dataTask.cancel()
            return
        }

        do {
            try UpdateStorage.writeAll(data, to: fd)
        } catch {
            failure = (error as? AutoUpdaterError) ?? .storageFailure(error.localizedDescription)
            lock.unlock()
            dataTask.cancel()
            return
        }

        hasher.update(data: data)
        bytesWritten = nextCount
        let progress = expectedSize > 0 ? min(1.0, Double(bytesWritten) / Double(expectedSize)) : 0.0
        let shouldReport = (progress - lastReportedProgress) >= 0.01 || progress >= 1.0
        if shouldReport {
            lastReportedProgress = progress
        }
        lock.unlock()

        if shouldReport {
            onProgress(progress)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        completed = true
        if fd >= 0 {
            _ = Darwin.fsync(fd)
            closeFileDescriptorIfNeeded()
        }
        let cont = continuation
        continuation = nil
        let result: Result<Void, Error>
        if let customErr = failure {
            result = .failure(customErr)
        } else if cancelledByTask || (error as? URLError)?.code == .cancelled {
            result = .failure(CancellationError())
        } else if let error {
            result = .failure(AutoUpdaterError.networkFailure(error.localizedDescription))
        } else if bytesWritten != expectedSize {
            result = .failure(AutoUpdaterError.sizeMismatch(expected: expectedSize, actual: bytesWritten))
        } else {
            let digest = Data(hasher.finalize())
            if !UpdateVerifier.constantTimeEqual(digest, expectedSHA256) {
                result = .failure(AutoUpdaterError.sha256Mismatch)
            } else {
                result = .success(())
            }
        }
        if cont == nil {
            completedResult = result
        }
        lock.unlock()

        if let cont {
            if case .success = result {
                onProgress(1.0)
            }
            cont.resume(with: result)
        }
    }
}

final class HTTPSUpdateNetworkClient: UpdateTransport, @unchecked Sendable {
    private static func makeEphemeralConfiguration(timeout: TimeInterval) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.waitsForConnectivity = false
        return config
    }

    func fetchManifest(urls: [URL], storage: UpdateStorage) async throws -> UpdateManifest {
        let httpsURLs = urls.compactMap { UpdateManifest.validatedHTTPSURL($0.absoluteString) }
        guard !httpsURLs.isEmpty else {
            throw AutoUpdaterError.invalidURL("未配置有效的 HTTPS 更新清单地址")
        }

        let cached = storage.loadManifestCache()
        var lastError: Error = AutoUpdaterError.networkFailure("所有更新清单地址均不可用")

        for url in httpsURLs {
            try Task.checkCancellation()
            do {
                let cachedETag = (cached?.url == url.absoluteString) ? cached?.etag : nil
                let manifest = try await fetchSingleManifest(
                    url: url,
                    cachedETag: cachedETag,
                    cachedManifest: (cached?.url == url.absoluteString) ? cached?.manifest : nil,
                    storage: storage
                )
                return manifest
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                lastError = error
            }
        }
        throw lastError
    }

    private func fetchSingleManifest(
        url: URL,
        cachedETag: String?,
        cachedManifest: UpdateManifest?,
        storage: UpdateStorage
    ) async throws -> UpdateManifest {
        let (statusCode, etag, body) = try await performManifestGET(url: url, ifNoneMatch: cachedETag)
        if statusCode == 304 {
            if let cachedManifest {
                do {
                    try cachedManifest.validate()
                    return cachedManifest
                } catch {
                    // Self-heal corrupted or incompatible cached manifest by falling through to unconditional fetch.
                }
            }
            let (retryStatus, retryETag, retryBody) = try await performManifestGET(url: url, ifNoneMatch: nil)
            return try decodeValidateAndCacheManifest(
                statusCode: retryStatus,
                etag: retryETag,
                body: retryBody,
                url: url,
                storage: storage
            )
        }
        return try decodeValidateAndCacheManifest(
            statusCode: statusCode,
            etag: etag,
            body: body,
            url: url,
            storage: storage
        )
    }

    private func decodeValidateAndCacheManifest(
        statusCode: Int,
        etag: String?,
        body: Data,
        url: URL,
        storage: UpdateStorage
    ) throws -> UpdateManifest {
        guard statusCode == 200 else {
            throw AutoUpdaterError.networkFailure("更新清单返回 HTTP \(statusCode)")
        }
        guard !body.isEmpty else {
            throw AutoUpdaterError.invalidManifest("更新清单为空")
        }
        guard body.count <= AutoUpdaterConstants.maxManifestBytes else {
            throw AutoUpdaterError.manifestTooLarge
        }
        let manifest: UpdateManifest
        do {
            manifest = try JSONDecoder().decode(UpdateManifest.self, from: body)
        } catch {
            throw AutoUpdaterError.invalidManifest("JSON 解析失败")
        }
        try manifest.validate()
        let record = ManifestCacheRecord(url: url.absoluteString, etag: etag, fetchedAt: Date(), manifest: manifest)
        try? storage.saveManifestCache(record)
        return manifest
    }

    private func performManifestGET(url: URL, ifNoneMatch: String?) async throws -> (Int, String?, Data) {
        let delegate = HTTPSManifestSessionDelegate(maxBytes: AutoUpdaterConstants.maxManifestBytes)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(
            configuration: Self.makeEphemeralConfiguration(timeout: AutoUpdaterConstants.manifestTimeoutSeconds),
            delegate: delegate,
            delegateQueue: queue
        )

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = AutoUpdaterConstants.manifestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("AirCue-Updater/1.0", forHTTPHeaderField: "User-Agent")
        if let ifNoneMatch, !ifNoneMatch.isEmpty {
            request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }

        let task = session.dataTask(with: request)
        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                delegate.start(task, continuation: cont)
            }
        } onCancel: {
            delegate.markCancelledByTask()
            task.cancel()
        }
    }

    func downloadArchive(
        manifest: UpdateManifest,
        destinationZipURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try manifest.validate()
        guard let expectedSHA256 = UpdateVerifier.hexToData(manifest.artifact.sha256),
              expectedSHA256.count == 32 else {
            throw AutoUpdaterError.invalidManifest("更新包 SHA-256 摘要无效")
        }

        let candidateURLs = manifest.allDownloadURLs
        guard !candidateURLs.isEmpty else {
            throw AutoUpdaterError.invalidURL("更新清单缺少有效的 HTTPS 下载地址")
        }

        let stageParent = destinationZipURL.deletingLastPathComponent()
        try UpdateStorage.ensureSecureDirectory(stageParent)

        var lastError: Error = AutoUpdaterError.networkFailure("所有下载镜像均不可用")
        for url in candidateURLs {
            try Task.checkCancellation()
            _ = Darwin.unlink(destinationZipURL.path)
            let fd = Darwin.open(destinationZipURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else {
                throw AutoUpdaterError.storageFailure("无法创建下载文件（errno \(errno)）")
            }
            _ = Darwin.fchmod(fd, 0o600)

            let delegate = HTTPSArchiveDownloadDelegate(
                fd: fd,
                expectedSize: manifest.artifact.size,
                expectedSHA256: expectedSHA256,
                onProgress: onProgress
            )
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(
                configuration: Self.makeEphemeralConfiguration(timeout: AutoUpdaterConstants.archiveTimeoutSeconds),
                delegate: delegate,
                delegateQueue: queue
            )
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = AutoUpdaterConstants.archiveTimeoutSeconds
            request.setValue("AirCue-Updater/1.0", forHTTPHeaderField: "User-Agent")

            let task = session.dataTask(with: request)
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        delegate.start(task, continuation: cont)
                    }
                } onCancel: {
                    delegate.markCancelledByTask()
                    task.cancel()
                }
                session.finishTasksAndInvalidate()
                return
            } catch {
                session.invalidateAndCancel()
                _ = Darwin.unlink(destinationZipURL.path)
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                lastError = error
            }
        }
        throw lastError
    }
}

// MARK: - Cryptographic + Bundle Hygiene Verification Chain

enum UpdateVerifier {
    private static let maxWalkDepth: Int = 32
    private static let maxWalkEntries: Int = 25_000

    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for idx in 0..<lhs.count {
            diff |= lhs[idx] ^ rhs[idx]
        }
        return diff == 0
    }

    static func hexToData(_ hex: String) -> Data? {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count % 2 == 0 else { return nil }
        var out = Data()
        out.reserveCapacity(trimmed.count / 2)
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let next = trimmed.index(idx, offsetBy: 2)
            guard let byte = UInt8(trimmed[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }

    static func dataToHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Step 1 — Pre-Extraction Constant-Time Zip SHA-256 Verification

    static func verifyArchiveSHA256(at zipURL: URL, expectedHex: String, expectedSize: UInt64) throws {
        guard expectedSize > 0, expectedSize <= AutoUpdaterConstants.maxArchiveBytes else {
            throw AutoUpdaterError.archiveTooLarge
        }
        guard let expectedDigest = hexToData(expectedHex), expectedDigest.count == 32 else {
            throw AutoUpdaterError.invalidManifest("更新包 SHA-256 摘要格式无效")
        }
        var st = stat()
        guard Darwin.lstat(zipURL.path, &st) == 0 else {
            throw AutoUpdaterError.storageFailure("找不到待校验的更新包文件")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_nlink == 1,
              st.st_uid == Darwin.geteuid() else {
            throw AutoUpdaterError.bundleHygieneFailed("待校验更新包文件属性异常")
        }
        let actualSize = UInt64(max(0, st.st_size))
        guard actualSize == expectedSize else {
            throw AutoUpdaterError.sizeMismatch(expected: expectedSize, actual: actualSize)
        }

        let fd = Darwin.open(zipURL.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw AutoUpdaterError.storageFailure("无法打开更新包进行哈希校验（errno \(errno)）")
        }
        defer { _ = Darwin.close(fd) }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var totalRead: UInt64 = 0
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw AutoUpdaterError.storageFailure("读取更新包失败（errno \(errno)）")
            }
            if count == 0 { break }
            totalRead += UInt64(count)
            if totalRead > expectedSize {
                throw AutoUpdaterError.sizeMismatch(expected: expectedSize, actual: totalRead)
            }
            buffer.withUnsafeBytes { ptr in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: ptr.prefix(count)))
            }
        }
        guard totalRead == expectedSize else {
            throw AutoUpdaterError.sizeMismatch(expected: expectedSize, actual: totalRead)
        }

        let actualDigest = Data(hasher.finalize())
        guard constantTimeEqual(actualDigest, expectedDigest) else {
            throw AutoUpdaterError.sha256Mismatch
        }
    }

    // MARK: Step 2 — Safe Unpack via /usr/bin/ditto -x -k

    static func extractZip(_ zipURL: URL, into stageDirectory: URL) throws -> URL {
        var stageStat = stat()
        guard Darwin.lstat(stageDirectory.path, &stageStat) == 0,
              (stageStat.st_mode & S_IFMT) == S_IFDIR,
              stageStat.st_uid == Darwin.geteuid() else {
            throw AutoUpdaterError.storageFailure("暂存目录权限校验失败")
        }

        let extractDir = stageDirectory.appendingPathComponent("unpacked", isDirectory: true)
        try UpdateStorage.ensureSecureDirectory(extractDir)

        let result = try runCleanSubprocess(
            executable: "/usr/bin/ditto",
            arguments: ["-x", "-k", "--norsrc", "--noacl", zipURL.path, extractDir.path],
            timeoutSeconds: 60.0
        )
        guard result.exitCode == 0 else {
            throw AutoUpdaterError.extractionFailed(result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr)
        }

        let topLevel = try FileManager.default.contentsOfDirectory(atPath: extractDir.path)
            .filter { $0 != "__MACOSX" && $0 != ".DS_Store" }
        guard topLevel == [AutoUpdaterConstants.appBundleName] else {
            throw AutoUpdaterError.extractionFailed("解压内容顶层仅允许包含 \(AutoUpdaterConstants.appBundleName)")
        }
        let appURL = extractDir.appendingPathComponent(topLevel[0], isDirectory: true)
        var appStat = stat()
        guard Darwin.lstat(appURL.path, &appStat) == 0,
              (appStat.st_mode & S_IFMT) == S_IFDIR else {
            throw AutoUpdaterError.bundleHygieneFailed("解压出的应用包不是有效目录")
        }
        return appURL
    }

    // MARK: Step 3 — Bundle Hygiene Walk (Swift port of sign-local.py check_bundle)

    static func checkBundleHygiene(at appURL: URL) throws {
        var rootStat = stat()
        guard Darwin.lstat(appURL.path, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw AutoUpdaterError.bundleHygieneFailed("应用包路径不是真实目录或为符号链接")
        }

        let resolvedAppRoot = AutoUpdaterIsolation.canonicalizePath(appURL.path)
        let frameworksDirPath = URL(fileURLWithPath: resolvedAppRoot, isDirectory: true)
            .appendingPathComponent("Contents/Frameworks", isDirectory: true).path

        // Collect direct non-symlink *.framework directories under Contents/Frameworks.
        var validFrameworks: [(path: String, resolvedPath: String)] = []
        var fwDirStat = stat()
        if Darwin.lstat(frameworksDirPath, &fwDirStat) == 0,
           (fwDirStat.st_mode & S_IFMT) == S_IFDIR,
           let dir = Darwin.opendir(frameworksDirPath) {
            defer { Darwin.closedir(dir) }
            while let entryPtr = Darwin.readdir(dir) {
                let name = withUnsafePointer(to: &entryPtr.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                        String(cString: $0)
                    }
                }
                guard name != ".", name != "..", name.hasSuffix(".framework") else { continue }
                let fwPath = frameworksDirPath + "/" + name
                var fwStat = stat()
                if Darwin.lstat(fwPath, &fwStat) == 0, (fwStat.st_mode & S_IFMT) == S_IFDIR {
                    validFrameworks.append((path: fwPath, resolvedPath: AutoUpdaterIsolation.canonicalizePath(fwPath)))
                }
            }
        }

        var entryCount = 0

        func walk(directoryPath: String, depth: Int) throws {
            guard depth <= maxWalkDepth else {
                throw AutoUpdaterError.bundleHygieneFailed("应用包目录嵌套过深")
            }
            guard let dir = Darwin.opendir(directoryPath) else {
                throw AutoUpdaterError.bundleHygieneFailed("无法遍历应用包目录：\(directoryPath)")
            }
            defer { Darwin.closedir(dir) }

            while let entryPtr = Darwin.readdir(dir) {
                let name = withUnsafePointer(to: &entryPtr.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }
                entryCount += 1
                guard entryCount <= maxWalkEntries else {
                    throw AutoUpdaterError.bundleHygieneFailed("应用包文件数量超出安全上限")
                }

                let fullPath = directoryPath + "/" + name
                var st = stat()
                guard Darwin.lstat(fullPath, &st) == 0 else {
                    throw AutoUpdaterError.bundleHygieneFailed("无法读取文件属性：\(name)")
                }

                let fileType = st.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    guard let ownerFramework = validFrameworks.first(where: { fullPath.hasPrefix($0.path + "/") }) else {
                        throw AutoUpdaterError.bundleHygieneFailed("应用包在 Frameworks 外包含符号链接：\(name)")
                    }
                    var linkBuf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                    let linkLen = Darwin.readlink(fullPath, &linkBuf, Int(PATH_MAX))
                    guard linkLen > 0 && linkLen < Int(PATH_MAX) else {
                        throw AutoUpdaterError.bundleHygieneFailed("无法读取框架内符号链接目标或路径过长：\(name)")
                    }
                    linkBuf[linkLen] = 0
                    let target = String(cString: linkBuf)
                    guard !target.isEmpty, !target.hasPrefix("/") else {
                        throw AutoUpdaterError.bundleHygieneFailed("框架内禁止绝对路径符号链接：\(name)")
                    }
                    // Verify intermediate `..` components never escape above ownerFramework at any step.
                    let relativeParent: String
                    if directoryPath == ownerFramework.path {
                        relativeParent = ""
                    } else if directoryPath.hasPrefix(ownerFramework.path + "/") {
                        relativeParent = String(directoryPath.dropFirst(ownerFramework.path.count + 1))
                    } else {
                        throw AutoUpdaterError.bundleHygieneFailed("框架内符号链接路径异常：\(name)")
                    }
                    var relDepth = relativeParent.isEmpty ? 0 : relativeParent.split(separator: "/").count
                    for comp in target.split(separator: "/") {
                        if comp == "." {
                            continue
                        } else if comp == ".." {
                            relDepth -= 1
                            guard relDepth >= 0 else {
                                throw AutoUpdaterError.bundleHygieneFailed("框架内符号链接中间路径越界：\(name)")
                            }
                        } else {
                            relDepth += 1
                        }
                    }
                    let combined = URL(fileURLWithPath: directoryPath, isDirectory: true)
                        .appendingPathComponent(target).path
                    guard let resolvedCStr = Darwin.realpath(combined, nil) else {
                        throw AutoUpdaterError.bundleHygieneFailed("框架内符号链接指向不存在的目标：\(name)")
                    }
                    defer { free(resolvedCStr) }
                    let resolvedTarget = String(cString: resolvedCStr)
                    guard resolvedTarget == ownerFramework.resolvedPath
                            || resolvedTarget.hasPrefix(ownerFramework.resolvedPath + "/") else {
                        throw AutoUpdaterError.bundleHygieneFailed("框架内符号链接越界：\(name)")
                    }
                    continue
                }

                if fileType == S_IFDIR {
                    try walk(directoryPath: fullPath, depth: depth + 1)
                } else if fileType == S_IFREG {
                    guard st.st_nlink == 1 else {
                        throw AutoUpdaterError.bundleHygieneFailed("应用包内禁止硬链接文件：\(name)")
                    }
                    guard (st.st_mode & (S_ISUID | S_ISGID)) == 0 else {
                        throw AutoUpdaterError.bundleHygieneFailed("应用包内禁止特权位可执行文件：\(name)")
                    }
                } else {
                    throw AutoUpdaterError.bundleHygieneFailed("应用包内包含特殊文件节点：\(name)")
                }
            }
        }

        try walk(directoryPath: resolvedAppRoot, depth: 0)

        let binaryPath = resolvedAppRoot + "/Contents/MacOS/" + AutoUpdaterConstants.executableName
        var binStat = stat()
        guard Darwin.lstat(binaryPath, &binStat) == 0,
              (binStat.st_mode & S_IFMT) == S_IFREG,
              binStat.st_nlink == 1,
              Darwin.access(binaryPath, X_OK) == 0 else {
            throw AutoUpdaterError.bundleHygieneFailed("主可执行文件缺失或不可执行")
        }
    }

    // MARK: Step 4 — Candidate Info.plist Extraction, MinOS, Monotonic Upgrade & Blacklist

    static func inspectAndValidateCandidatePlist(
        at appURL: URL,
        manifest: UpdateManifest,
        runningVersion: SemanticVersion,
        runningBuild: UInt64,
        failedBuilds: [FailedBuildRecord],
        expectedBundleID: String = AutoUpdaterConstants.bundleIdentifier,
        osVersionCheck: ((OperatingSystemVersion) -> Bool)? = nil
    ) throws -> (version: SemanticVersion, build: UInt64) {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        var plistStat = stat()
        guard Darwin.lstat(plistURL.path, &plistStat) == 0,
              (plistStat.st_mode & S_IFMT) == S_IFREG,
              plistStat.st_nlink == 1 else {
            throw AutoUpdaterError.invalidCandidatePlist("缺少合法的 Contents/Info.plist")
        }

        let plistData = try Data(contentsOf: plistURL)
        guard let rawPlist = try PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: nil
        ) as? [String: Any] else {
            throw AutoUpdaterError.invalidCandidatePlist("Info.plist 根节点不是字典")
        }

        guard let bundleID = rawPlist["CFBundleIdentifier"] as? String,
              bundleID == expectedBundleID else {
            throw AutoUpdaterError.invalidCandidatePlist("CFBundleIdentifier 不匹配")
        }
        guard let executable = rawPlist["CFBundleExecutable"] as? String,
              executable == AutoUpdaterConstants.executableName else {
            throw AutoUpdaterError.invalidCandidatePlist("CFBundleExecutable 不匹配")
        }
        guard let pkgType = rawPlist["CFBundlePackageType"] as? String,
              pkgType == AutoUpdaterConstants.packageType else {
            throw AutoUpdaterError.invalidCandidatePlist("CFBundlePackageType 不匹配")
        }
        guard let shortVersionStr = rawPlist["CFBundleShortVersionString"] as? String,
              let candidateSemver = SemanticVersion(shortVersionStr) else {
            throw AutoUpdaterError.invalidCandidatePlist("CFBundleShortVersionString 格式无效")
        }
        guard let bundleVersionStr = rawPlist["CFBundleVersion"] as? String,
              let candidateBuild = UInt64(bundleVersionStr.trimmingCharacters(in: .whitespacesAndNewlines)),
              candidateBuild > 0 else {
            throw AutoUpdaterError.invalidCandidatePlist("CFBundleVersion 不是有效正整数")
        }

        // Cross-check candidate Info.plist against manifest claims (never trust manifest alone).
        if let manifestSemver = manifest.semanticVersion, candidateSemver != manifestSemver {
            throw AutoUpdaterError.invalidCandidatePlist("候选包实际版本（\(candidateSemver)）与清单（\(manifest.version)）不符")
        }
        guard candidateBuild == manifest.build else {
            throw AutoUpdaterError.invalidCandidatePlist("候选包实际构建号（\(candidateBuild)）与清单（\(manifest.build)）不符")
        }

        // Enforce LSMinimumSystemVersion (from candidate Info.plist AND manifest.minOS).
        let isAtLeast = osVersionCheck ?? { ProcessInfo.processInfo.isOperatingSystemAtLeast($0) }
        if let plistMinOS = rawPlist["LSMinimumSystemVersion"] as? String {
            guard let requiredOS = SemanticVersion.parseOSVersion(plistMinOS) else {
                throw AutoUpdaterError.invalidCandidatePlist("LSMinimumSystemVersion 格式无效：\(plistMinOS)")
            }
            guard isAtLeast(requiredOS) else {
                throw AutoUpdaterError.unsupportedOS(required: plistMinOS)
            }
        }
        if let manifestOS = SemanticVersion.parseOSVersion(manifest.minOS) {
            guard isAtLeast(manifestOS) else {
                throw AutoUpdaterError.unsupportedOS(required: manifest.minOS)
            }
        }

        // Strict monotonic upgrade: build MUST strictly increase and semver MUST NOT decrease.
        guard candidateBuild > runningBuild && candidateSemver >= runningVersion else {
            throw AutoUpdaterError.notAnUpgrade(runningBuild: runningBuild, candidateBuild: candidateBuild)
        }

        // Reject blacklisted builds before touching code signing or quarantine.
        if UpdateStorage.isBuildBlacklisted(build: candidateBuild, cdhash: nil, in: failedBuilds) {
            throw AutoUpdaterError.blacklistedBuild(candidateBuild)
        }

        return (version: candidateSemver, build: candidateBuild)
    }

    // MARK: Step 5 — SecCodeCopySelf Running Identity & Leaf DER SHA-256

    static func inspectRunningAppSigning() -> RunningSigningStatus {
        var selfCode: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess, let selfCode else {
            return .unsigned
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode else {
            return .unsigned
        }
        return extractSigningStatus(from: staticCode)
    }

    static func inspectBundleSigning(at appURL: URL) throws -> BundleSigningInfo {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(appURL as CFURL, SecCSFlags(), &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw AutoUpdaterError.unsignedOrAdHoc("无法加载签名信息（OSStatus \(createStatus)）")
        }
        var infoCF: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoCF
        )
        guard infoStatus == errSecSuccess, let dict = infoCF as? [String: Any] else {
            throw AutoUpdaterError.unsignedOrAdHoc("无法读取代码签名信息（OSStatus \(infoStatus)）")
        }

        let flags = dict[kSecCodeInfoFlags as String] as? UInt32 ?? 0
        let isAdHoc = (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0
        let identifier = dict[kSecCodeInfoIdentifier as String] as? String ?? ""
        let uniqueData = dict[kSecCodeInfoUnique as String] as? Data ?? Data()
        let cdhash = dataToHex(uniqueData)

        var req: SecRequirement?
        var reqStrCF: CFString?
        var designatedRequirement = ""
        if SecCodeCopyDesignatedRequirement(staticCode, SecCSFlags(), &req) == errSecSuccess,
           let req,
           SecRequirementCopyString(req, SecCSFlags(), &reqStrCF) == errSecSuccess,
           let reqStr = reqStrCF as String? {
            designatedRequirement = reqStr
        }

        if isAdHoc || designatedRequirement.hasPrefix("cdhash ") {
            throw AutoUpdaterError.unsignedOrAdHoc("拒绝临时签名应用包")
        }
        guard let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leafCert = certs.first else {
            throw AutoUpdaterError.unsignedOrAdHoc("应用包缺少签名叶证书")
        }
        let leafDER = SecCertificateCopyData(leafCert) as Data
        guard !leafDER.isEmpty else {
            throw AutoUpdaterError.unsignedOrAdHoc("无法提取签名叶证书 DER 数据")
        }
        let leafSHA256 = dataToHex(Data(SHA256.hash(data: leafDER)))

        return BundleSigningInfo(
            identifier: identifier,
            designatedRequirement: designatedRequirement,
            leafCertSHA256: leafSHA256,
            cdhash: cdhash,
            isAdHoc: false
        )
    }

    private static func extractSigningStatus(from staticCode: SecStaticCode) -> RunningSigningStatus {
        var infoCF: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoCF
        )
        guard infoStatus == errSecSuccess, let dict = infoCF as? [String: Any] else {
            return .unsigned
        }
        let flags = dict[kSecCodeInfoFlags as String] as? UInt32 ?? 0
        if (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0 {
            return .adHoc
        }
        guard let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leafCert = certs.first else {
            return .unsigned
        }
        let leafDER = SecCertificateCopyData(leafCert) as Data
        guard !leafDER.isEmpty else {
            return .invalid("无法读取叶证书 DER 数据")
        }
        var req: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, SecCSFlags(), &req) == errSecSuccess,
              let req else {
            return .invalid("无法提取当前应用指定要求")
        }
        var reqStrCF: CFString?
        guard SecRequirementCopyString(req, SecCSFlags(), &reqStrCF) == errSecSuccess,
              let dr = reqStrCF as String?,
              !dr.isEmpty else {
            return .invalid("当前应用指定要求为空")
        }
        if dr.hasPrefix("cdhash ") {
            return .adHoc
        }
        let leafHex = dataToHex(Data(SHA256.hash(data: leafDER)))
        return .signed(designatedRequirement: dr, leafCertSHA256: leafHex)
    }

    // MARK: Step 6 — Bidirectional codesign -R + Leaf Certificate DER SHA-256 Pinning

    /// Early manifest leaf-certificate pin check. Only enforces when `runningSigning` is `.signed(...)`
    /// so unsigned DI test fixtures keep working cleanly.
    static func verifyManifestLeafPin(manifest: UpdateManifest, runningSigning: RunningSigningStatus) throws {
        guard case .signed(_, let runningLeafSHA256) = runningSigning else { return }
        guard let runningDigest = hexToData(runningLeafSHA256),
              runningDigest.count == 32,
              let manifestDigest = hexToData(manifest.signing.certSHA256),
              manifestDigest.count == 32,
              constantTimeEqual(manifestDigest, runningDigest) else {
            throw AutoUpdaterError.certificatePinMismatch
        }
    }

    /// Verifies the candidate Mach-O executable slices via `/usr/bin/lipo -archs`.
    /// Kept outside `checkBundleHygiene` so non-Mach-O unit-test stub bundles remain testable.
    static func verifyCandidateArchitecture(
        at appURL: URL,
        manifestArch: String? = nil,
        hostArch: String = AutoUpdaterConstants.hostArch
    ) throws {
        let binaryURL = appURL.appendingPathComponent("Contents/MacOS/\(AutoUpdaterConstants.executableName)")
        let lipo = try runCleanSubprocess(
            executable: "/usr/bin/lipo",
            arguments: ["-archs", binaryURL.path],
            timeoutSeconds: 15.0
        )
        guard lipo.exitCode == 0 else {
            throw AutoUpdaterError.invalidCandidatePlist("无法读取候选包 Mach-O 架构信息")
        }
        let slices = Set(lipo.stdout.split(whereSeparator: \.isWhitespace).map(String.init))
        guard slices.contains(hostArch) else {
            throw AutoUpdaterError.invalidCandidatePlist("候选包缺少当前设备架构切片：\(hostArch)")
        }
        if let manifestArch {
            if manifestArch == "universal" {
                guard slices.contains("arm64") && slices.contains("x86_64") else {
                    throw AutoUpdaterError.invalidCandidatePlist("universal 候选包缺少完整双架构切片")
                }
            } else {
                guard slices == [manifestArch] else {
                    throw AutoUpdaterError.invalidCandidatePlist("候选包实际架构与清单（\(manifestArch)）不符")
                }
            }
        }
    }

    static func verifyCandidateSignature(
        candidateApp: URL,
        runningApp: URL,
        runningSigning: RunningSigningStatus,
        manifestSigning: UpdateManifest.Signing?,
        manifestArch: String? = nil,
        expectedBundleID: String = AutoUpdaterConstants.bundleIdentifier
    ) throws -> BundleSigningInfo {
        guard case .signed(let runningDR, let runningLeafSHA256Hex) = runningSigning,
              let runningLeafDigest = hexToData(runningLeafSHA256Hex),
              runningLeafDigest.count == 32 else {
            throw AutoUpdaterError.unsignedOrAdHoc("当前运行中的应用未通过稳定签名校验")
        }

        // 0. Verify candidate Mach-O slice architecture matches host (and manifest arch when provided).
        try verifyCandidateArchitecture(at: candidateApp, manifestArch: manifestArch)

        // 1. Verify embedded frameworks inside candidate bundle (matching sign-local.py).
        try verifyEmbeddedFrameworks(at: candidateApp)

        // 2. Verify candidate deeply AND against running app's Designated Requirement.
        let verifyDeep = try runCleanSubprocess(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--strict", "--deep", "--verbose=2", candidateApp.path],
            timeoutSeconds: 30.0
        )
        guard verifyDeep.exitCode == 0 else {
            throw AutoUpdaterError.codeSignatureMismatch("候选包深度签名校验失败：\(verifyDeep.stderr)")
        }

        let forwardReq = try runCleanSubprocess(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--strict", "--deep", "--verbose=2", "-R", "=" + runningDR, candidateApp.path],
            timeoutSeconds: 30.0
        )
        guard forwardReq.exitCode == 0 else {
            throw AutoUpdaterError.codeSignatureMismatch("候选包不满足当前应用的指定要求")
        }

        // 3. Extract candidate host-slice metadata via codesign --display --verbose=3 -r- --arch <hostArch>.
        let display = try parseCodesignDisplay(
            at: candidateApp,
            expectedBundleID: expectedBundleID,
            arch: AutoUpdaterConstants.hostArch
        )

        // 4. Bidirectional check: verify running app satisfies candidate's Designated Requirement.
        let reverseReq = try runCleanSubprocess(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--strict", "--verbose=2", "-R", "=" + display.designatedRequirement, runningApp.path],
            timeoutSeconds: 30.0
        )
        guard reverseReq.exitCode == 0 else {
            throw AutoUpdaterError.codeSignatureMismatch("当前应用不满足候选包的指定要求（双向校验失败）")
        }

        // 5. Extract candidate leaf certificate DER SHA-256 via Security.framework and pin byte-for-byte.
        let bundleInfo = try inspectBundleSigning(at: candidateApp)
        guard bundleInfo.identifier == expectedBundleID else {
            throw AutoUpdaterError.codeSignatureMismatch("候选包签名标识不匹配")
        }
        guard let candidateLeafDigest = hexToData(bundleInfo.leafCertSHA256),
              candidateLeafDigest.count == 32 else {
            throw AutoUpdaterError.certificatePinMismatch
        }
        guard constantTimeEqual(candidateLeafDigest, runningLeafDigest) else {
            throw AutoUpdaterError.certificatePinMismatch
        }

        // Cross-check against manifest signing metadata when provided.
        if let manifestSigning {
            if !manifestSigning.certSHA256.isEmpty {
                guard let manifestCertDigest = hexToData(manifestSigning.certSHA256),
                      constantTimeEqual(candidateLeafDigest, manifestCertDigest) else {
                    throw AutoUpdaterError.certificatePinMismatch
                }
            }
            let expectedSliceCDHash = manifestSigning.expectedCDHash(for: AutoUpdaterConstants.hostArch)
            if !expectedSliceCDHash.isEmpty {
                guard let expectedCDHash = hexToData(expectedSliceCDHash),
                      let actualCDHash = hexToData(display.cdhash),
                      constantTimeEqual(actualCDHash, expectedCDHash) else {
                    throw AutoUpdaterError.codeSignatureMismatch("候选包 CDHash 与清单不一致")
                }
            }
        }

        return BundleSigningInfo(
            identifier: bundleInfo.identifier,
            designatedRequirement: display.designatedRequirement,
            leafCertSHA256: bundleInfo.leafCertSHA256,
            cdhash: display.cdhash,
            isAdHoc: false
        )
    }

    /// Standalone bundle re-verification used by the detached helper right before atomic swap or rollback.
    static func verifyStandaloneBundle(
        at appURL: URL,
        expectedDesignatedRequirement: String,
        expectedLeafCertSHA256: String,
        expectedBundleID: String = AutoUpdaterConstants.bundleIdentifier
    ) throws -> BundleSigningInfo {
        try checkBundleHygiene(at: appURL)
        try verifyEmbeddedFrameworks(at: appURL)

        let verifyResult = try runCleanSubprocess(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--strict", "--deep", "--verbose=2", "-R", "=" + expectedDesignatedRequirement, appURL.path],
            timeoutSeconds: 30.0
        )
        guard verifyResult.exitCode == 0 else {
            throw AutoUpdaterError.codeSignatureMismatch("应用包复验未通过：\(verifyResult.stderr)")
        }

        let display = try parseCodesignDisplay(at: appURL, expectedBundleID: expectedBundleID)
        let bundleInfo = try inspectBundleSigning(at: appURL)
        guard let expectedDigest = hexToData(expectedLeafCertSHA256),
              let actualDigest = hexToData(bundleInfo.leafCertSHA256),
              constantTimeEqual(actualDigest, expectedDigest) else {
            throw AutoUpdaterError.certificatePinMismatch
        }

        return BundleSigningInfo(
            identifier: bundleInfo.identifier,
            designatedRequirement: display.designatedRequirement,
            leafCertSHA256: bundleInfo.leafCertSHA256,
            cdhash: display.cdhash,
            isAdHoc: false
        )
    }

    private static func verifyEmbeddedFrameworks(at appURL: URL) throws {
        let frameworksDir = appURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        var st = stat()
        guard Darwin.lstat(frameworksDir.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            return
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: frameworksDir.path)) ?? []
        for name in names.sorted() where name.hasSuffix(".framework") {
            let fwURL = frameworksDir.appendingPathComponent(name, isDirectory: true)
            var fwStat = stat()
            guard Darwin.lstat(fwURL.path, &fwStat) == 0,
                  (fwStat.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            let result = try runCleanSubprocess(
                executable: "/usr/bin/codesign",
                arguments: ["--verify", "--strict", "--verbose=2", fwURL.path],
                timeoutSeconds: 30.0
            )
            guard result.exitCode == 0 else {
                throw AutoUpdaterError.codeSignatureMismatch("内嵌框架 \(name) 签名校验失败")
            }
        }
    }

    private static func parseCodesignDisplay(
        at appURL: URL,
        expectedBundleID: String,
        arch: String? = AutoUpdaterConstants.hostArch
    ) throws -> (designatedRequirement: String, cdhash: String) {
        var args = ["--display", "--verbose=3", "-r-"]
        if let arch, !arch.isEmpty, arch != "unknown" {
            args.append(contentsOf: ["--arch", arch])
        }
        args.append(appURL.path)
        let result = try runCleanSubprocess(
            executable: "/usr/bin/codesign",
            arguments: args,
            timeoutSeconds: 20.0
        )
        guard result.exitCode == 0 else {
            throw AutoUpdaterError.codeSignatureMismatch("无法读取签名元数据：\(result.stderr)")
        }
        let metadataLines = result.stderr.split(whereSeparator: \.isNewline).map(String.init)
        guard metadataLines.contains("Identifier=\(expectedBundleID)") else {
            throw AutoUpdaterError.codeSignatureMismatch("签名标识与 \(expectedBundleID) 不符")
        }
        if metadataLines.contains("Signature=adhoc") {
            throw AutoUpdaterError.unsignedOrAdHoc("拒绝临时签名应用包")
        }
        let cdhashes = metadataLines.compactMap { line -> String? in
            line.hasPrefix("CDHash=") ? String(line.dropFirst("CDHash=".count)) : nil
        }
        guard cdhashes.count == 1, !cdhashes[0].isEmpty else {
            throw AutoUpdaterError.codeSignatureMismatch("无法提取唯一的 CDHash")
        }

        let stdoutTrimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let dr: String
        if stdoutTrimmed.hasPrefix("designated => ") {
            dr = String(stdoutTrimmed.dropFirst("designated => ".count))
        } else if stdoutTrimmed.hasPrefix("# designated => ") {
            dr = String(stdoutTrimmed.dropFirst("# designated => ".count))
        } else {
            throw AutoUpdaterError.codeSignatureMismatch("无法提取应用的指定要求")
        }
        guard !dr.isEmpty, !dr.hasPrefix("cdhash ") else {
            throw AutoUpdaterError.unsignedOrAdHoc("指定要求属于临时签名或无效")
        }
        return (designatedRequirement: dr, cdhash: cdhashes[0])
    }

    // MARK: Step 7 — Quarantine-After-Verify (Native removexattr XATTR_NOFOLLOW)

    static func stripQuarantineAttribute(at appURL: URL) throws {
        func removeAttr(at path: String) throws {
            let rc = Darwin.removexattr(path, AutoUpdaterConstants.quarantineAttribute, XATTR_NOFOLLOW)
            if rc != 0 && errno != ENOATTR && errno != ENOTSUP {
                throw AutoUpdaterError.quarantineRemovalFailed("errno \(errno)")
            }
        }

        let rootPath = AutoUpdaterIsolation.canonicalizePath(appURL.path)
        var rootStat = stat()
        guard Darwin.lstat(rootPath, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw AutoUpdaterError.quarantineRemovalFailed("目标不是有效应用目录")
        }
        try removeAttr(at: rootPath)

        func walkAndStrip(_ directoryPath: String, depth: Int) throws {
            guard depth <= maxWalkDepth else {
                throw AutoUpdaterError.quarantineRemovalFailed("目录嵌套过深，中止隔离属性清理")
            }
            guard let dir = Darwin.opendir(directoryPath) else {
                throw AutoUpdaterError.quarantineRemovalFailed("无法打开目录进行隔离属性清理（errno \(errno)）")
            }
            defer { Darwin.closedir(dir) }
            while let entryPtr = Darwin.readdir(dir) {
                let name = withUnsafePointer(to: &entryPtr.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }
                let fullPath = directoryPath + "/" + name
                var st = stat()
                guard Darwin.lstat(fullPath, &st) == 0 else {
                    throw AutoUpdaterError.quarantineRemovalFailed("读取文件属性失败：\(name)")
                }
                try removeAttr(at: fullPath)
                if (st.st_mode & S_IFMT) == S_IFDIR {
                    try walkAndStrip(fullPath, depth: depth + 1)
                }
            }
        }

        try walkAndStrip(rootPath, depth: 0)
    }

    // MARK: End-to-End 7-Step Orchestration

    static func verifyAndStage(
        zipURL: URL,
        stageDirectory: URL,
        manifest: UpdateManifest,
        runningAppURL: URL,
        runningVersion: SemanticVersion,
        runningBuild: UInt64,
        storage: UpdateStorage,
        runningSigningOverride: RunningSigningStatus? = nil
    ) throws -> StagedUpdate {
        try manifest.validate()
        try Task.checkCancellation()

        // Step 0: Early leaf-certificate pin check against running signing identity BEFORE touching ditto.
        let runningSigning = runningSigningOverride ?? inspectRunningAppSigning()
        try verifyManifestLeafPin(manifest: manifest, runningSigning: runningSigning)

        // Step 1: Constant-time zip SHA-256 verification BEFORE touching ditto.
        try verifyArchiveSHA256(
            at: zipURL,
            expectedHex: manifest.artifact.sha256,
            expectedSize: manifest.artifact.size
        )
        try Task.checkCancellation()

        // Step 2: Safe unpack via /usr/bin/ditto -x -k --norsrc --noacl into private 0700 stage directory.
        let candidateApp = try extractZip(zipURL, into: stageDirectory)
        try Task.checkCancellation()

        // Step 3: Strict bundle hygiene walk (lstat, no external symlinks, no hardlinks/devices).
        try checkBundleHygiene(at: candidateApp)
        try Task.checkCancellation()

        // Step 4: Inspect candidate's actual Info.plist + MinOS + strict monotonic upgrade + blacklist.
        let failedBuilds = storage.loadFailedBuilds()
        let plistInfo = try inspectAndValidateCandidatePlist(
            at: candidateApp,
            manifest: manifest,
            runningVersion: runningVersion,
            runningBuild: runningBuild,
            failedBuilds: failedBuilds
        )
        try Task.checkCancellation()

        // Step 5 & Step 6: Bidirectional codesign -R + Mach-O arch slice + leaf DER SHA-256 pin match.
        let verifiedSigning = try verifyCandidateSignature(
            candidateApp: candidateApp,
            runningApp: runningAppURL,
            runningSigning: runningSigning,
            manifestSigning: manifest.signing,
            manifestArch: manifest.arch
        )
        try Task.checkCancellation()

        // Re-check blacklist with verified CDHash.
        if UpdateStorage.isBuildBlacklisted(build: plistInfo.build, cdhash: verifiedSigning.cdhash, in: failedBuilds) {
            throw AutoUpdaterError.blacklistedBuild(plistInfo.build)
        }

        // Step 7: Quarantine-After-Verify (ONLY after Steps 1–6 pass 100%).
        try stripQuarantineAttribute(at: candidateApp)

        // Remove downloaded zip archive once the unpacked candidate is verified to save disk space.
        _ = Darwin.unlink(zipURL.path)

        return StagedUpdate(
            manifest: manifest,
            stageDirectoryPath: stageDirectory.path,
            stagedAppPath: candidateApp.path,
            candidateVersion: plistInfo.version.description,
            candidateBuild: plistInfo.build,
            candidateCDHash: verifiedSigning.cdhash,
            candidateLeafCertSHA256: verifiedSigning.leafCertSHA256,
            candidateDesignatedRequirement: verifiedSigning.designatedRequirement,
            verifiedAt: Date()
        )
    }

    // MARK: Deadlock-Free Clean Subprocess Runner

    struct SubprocessResult: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    static func runCleanSubprocess(
        executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval,
        environment: [String: String]? = nil
    ) throws -> SubprocessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment ?? ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()

        // Drain stdout and stderr concurrently to eliminate pipe-buffer deadlocks.
        let ioGroup = DispatchGroup()
        let outBox = LockedDataBox()
        let errBox = LockedDataBox()

        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            outBox.set(data)
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            errBox.set(data)
            ioGroup.leave()
        }

        let waitSem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            process.waitUntilExit()
            waitSem.signal()
        }

        if waitSem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            process.terminate()
            if waitSem.wait(timeout: .now() + 2.0) == .timedOut {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                _ = waitSem.wait(timeout: .now() + 2.0)
            }
            _ = ioGroup.wait(timeout: .now() + 2.0)
            throw AutoUpdaterError.extractionFailed("系统工具执行超时：\(executable)")
        }

        _ = ioGroup.wait(timeout: .now() + 5.0)
        let stdoutStr = String(data: outBox.get(), encoding: .utf8) ?? ""
        let stderrStr = String(data: errBox.get(), encoding: .utf8) ?? ""
        return SubprocessResult(exitCode: process.terminationStatus, stdout: stdoutStr, stderr: stderrStr)
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Data()

    func set(_ data: Data) {
        lock.lock()
        value = data
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

// MARK: - Zero-Extra-Binary Detached Helper & One-Shot 10s Crash Rollback

enum AutoUpdateHelper {
    /// Entrypoint invoked at the very top of `AirCueApp.main()` BEFORE `NSApplication.shared` or SQLite init.
    /// Returns `nil` immediately when `--apply-update-helper` is not present.
    static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Int32? {
        guard arguments.contains(AutoUpdaterConstants.helperFlag) else { return nil }
        if Darwin.getsid(0) != Darwin.getpid() {
            _ = Darwin.setsid()
        }
        guard let stateIndex = arguments.firstIndex(of: AutoUpdaterConstants.helperStateFlag),
              stateIndex + 1 < arguments.count else {
            return 2
        }
        let statePath = arguments[stateIndex + 1]
        return execute(stateFilePath: statePath)
    }

    /// Builds a sanitized user session environment for relaunching AirCue (preserving locale/HOME/TMPDIR
    /// without `LC_ALL=C` and stripping dynamic-linker / injection environment variables).
    static func sanitizedUserEnvironment(
        from baseEnv: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        let allowedKeys = [
            "HOME",
            "USER",
            "LOGNAME",
            "TMPDIR",
            "SHELL",
            "PATH",
            "LANG",
            "LC_CTYPE",
            "__CF_USER_TEXT_ENCODING"
        ]
        var sanitized: [String: String] = [:]
        for key in allowedKeys {
            if let value = baseEnv[key], !value.isEmpty {
                sanitized[key] = value
            }
        }
        if sanitized["PATH"] == nil {
            sanitized["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        }
        return sanitized
    }

    /// Spawns the known-good running binary in a detached session via `posix_spawn` + `POSIX_SPAWN_SETSID`.
    static func spawn(
        executablePath: String,
        stateFilePath: String,
        updatesDirectory: URL
    ) throws -> pid_t {
        let resolvedExec = AutoUpdaterIsolation.canonicalizePath(executablePath)
        var execStat = stat()
        guard Darwin.lstat(resolvedExec, &execStat) == 0,
              (execStat.st_mode & S_IFMT) == S_IFREG,
              Darwin.access(resolvedExec, X_OK) == 0 else {
            throw AutoUpdaterError.helperSpawnFailed("无法定位当前可执行文件")
        }

        try UpdateStorage.ensureSecureDirectory(updatesDirectory)
        let logPath = updatesDirectory.appendingPathComponent("helper.log").path

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        if !UpdateStorage.isSymlink(logPath) {
            posix_spawn_file_actions_addopen(
                &actions,
                STDOUT_FILENO,
                logPath,
                O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW,
                0o600
            )
            posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

        let argvStrings = [
            resolvedExec,
            AutoUpdaterConstants.helperFlag,
            AutoUpdaterConstants.helperStateFlag,
            stateFilePath
        ]
        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer { cArgv.forEach { if let p = $0 { free(p) } } }

        let envPairs = sanitizedUserEnvironment().map { "\($0.key)=\($0.value)" }
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envPairs.map { strdup($0) } + [nil]
        defer { cEnvp.forEach { if let p = $0 { free(p) } } }

        var childPID: pid_t = 0
        let rc = Darwin.posix_spawn(&childPID, resolvedExec, &actions, &attr, &cArgv, &cEnvp)
        guard rc == 0 else {
            throw AutoUpdaterError.helperSpawnFailed("posix_spawn 失败（errno \(rc)）")
        }
        return childPID
    }

    /// Waits for `pid` exit using `kqueue(EVFILT_PROC, NOTE_EXIT)` with a monotonic deadline.
    /// Returns `true` if the process exited before the timeout (or already exited with `ESRCH`).
    static func waitForProcessExit(pid: pid_t, timeoutSeconds: Double) -> Bool {
        guard pid > 0 else { return true }
        let kq = Darwin.kqueue()
        guard kq >= 0 else {
            return fallbackPollForExit(pid: pid, timeoutSeconds: timeoutSeconds)
        }
        defer { _ = Darwin.close(kq) }

        var change = kevent(
            ident: UInt(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        var event = kevent()
        let deadline = monotonicNow() + max(0.0, timeoutSeconds)

        var registered = false
        while true {
            let remaining = deadline - monotonicNow()
            if remaining <= 0 {
                // Final non-blocking check in case process exited right at deadline.
                return Darwin.kill(pid, 0) != 0 && errno == ESRCH
            }
            var ts = timespec(
                tv_sec: Int(remaining),
                tv_nsec: Int((remaining - floor(remaining)) * 1_000_000_000)
            )
            let nev: Int32
            if !registered {
                nev = kevent(kq, &change, 1, &event, 1, &ts)
                if nev < 0 && errno == ESRCH {
                    return true
                }
                if nev >= 0 {
                    registered = true
                }
                if nev == 0 {
                    return Darwin.kill(pid, 0) != 0 && errno == ESRCH
                }
            } else {
                nev = kevent(kq, nil, 0, &event, 1, &ts)
            }

            if nev > 0 {
                if (event.flags & UInt16(EV_ERROR)) != 0 {
                    return Int32(event.data) == ESRCH
                }
                if (event.fflags & UInt32(NOTE_EXIT)) != 0 {
                    return true
                }
            } else if nev == 0 {
                return Darwin.kill(pid, 0) != 0 && errno == ESRCH
            } else {
                if errno == EINTR { continue }
                if errno == ESRCH { return true }
                return false
            }
        }
    }

    private static func fallbackPollForExit(pid: pid_t, timeoutSeconds: Double) -> Bool {
        let deadline = monotonicNow() + max(0.0, timeoutSeconds)
        while monotonicNow() < deadline {
            if Darwin.kill(pid, 0) != 0 && errno == ESRCH { return true }
            usleep(50_000)
        }
        return Darwin.kill(pid, 0) != 0 && errno == ESRCH
    }

    private static func monotonicNow() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0
    }

    /// Executes the full detached swap + 10s health monitor + one-shot rollback flow.
    static func execute(
        stateFilePath: String,
        runningSigningOverride: RunningSigningStatus? = nil
    ) -> Int32 {
        let stateURL = URL(fileURLWithPath: stateFilePath)

        // Validate stateURL strictly BEFORE registering any unlink defer so arbitrary paths can never be deleted.
        guard !UpdateStorage.isSymlink(stateURL.path),
              stateURL.lastPathComponent.hasPrefix("helper-state-"),
              stateURL.pathExtension == "json" else {
            return 10
        }
        var stateStat = stat()
        guard Darwin.lstat(stateURL.path, &stateStat) == 0,
              (stateStat.st_mode & S_IFMT) == S_IFREG,
              stateStat.st_uid == Darwin.geteuid(),
              stateStat.st_nlink == 1 else {
            return 10
        }
        guard let stateData = try? UpdateStorage.readPrivateFile(at: stateURL, maxBytes: AutoUpdaterConstants.maxLocalReceiptBytes),
              let state = try? UpdateStorage.makeDecoder().decode(HelperApplyState.self, from: stateData) else {
            return 10
        }

        let resolvedUpdatesDir = AutoUpdaterIsolation.canonicalizePath(state.updatesDirectoryPath)
        let resolvedStateParent = AutoUpdaterIsolation.canonicalizePath(stateURL.deletingLastPathComponent().path)
        let resolvedStageDir = AutoUpdaterIsolation.canonicalizePath(state.stageDirectoryPath)
        let resolvedStagedApp = AutoUpdaterIsolation.canonicalizePath(state.stagedAppPath)
        let targetURL = URL(fileURLWithPath: state.targetAppPath, isDirectory: true)
        let stagedURL = URL(fileURLWithPath: state.stagedAppPath, isDirectory: true)

        guard !resolvedUpdatesDir.isEmpty,
              resolvedStateParent == resolvedUpdatesDir,
              resolvedStageDir.hasPrefix(resolvedUpdatesDir + "/"),
              resolvedStagedApp.hasPrefix(resolvedStageDir + "/"),
              targetURL.lastPathComponent == AutoUpdaterConstants.appBundleName,
              stagedURL.lastPathComponent == AutoUpdaterConstants.appBundleName else {
            return 10
        }

        // State file ownership & containment verified; safe to clean up on exit.
        defer { _ = Darwin.unlink(stateURL.path) }

        // Verify running helper's own SecCode identity matches the expected signing requirement & leaf pin.
        let selfSigning = runningSigningOverride ?? UpdateVerifier.inspectRunningAppSigning()
        guard case .signed(let selfDR, let selfLeafSHA256) = selfSigning,
              selfDR == state.expectedDesignatedRequirement,
              let selfLeafDigest = UpdateVerifier.hexToData(selfLeafSHA256),
              let expectedLeafDigest = UpdateVerifier.hexToData(state.expectedLeafCertSHA256),
              selfLeafDigest.count == 32,
              UpdateVerifier.constantTimeEqual(selfLeafDigest, expectedLeafDigest) else {
            return 9
        }

        let storage = UpdateStorage(updatesDirectory: URL(fileURLWithPath: state.updatesDirectoryPath, isDirectory: true))
        do {
            try UpdateStorage.ensureSecureDirectory(storage.updatesDirectory)
        } catch {
            return 11
        }

        // 1. Acquire exclusive non-blocking flock on Updates/updater.lock (never unlink lockfile).
        guard !UpdateStorage.isSymlink(storage.updaterLockURL.path) else { return 12 }
        let lockFD = Darwin.open(storage.updaterLockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard lockFD >= 0 else { return 13 }
        _ = Darwin.fchmod(lockFD, 0o600)
        guard updaterBsdFlock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            _ = Darwin.close(lockFD)
            return 14
        }
        defer {
            _ = updaterBsdFlock(lockFD, LOCK_UN)
            _ = Darwin.close(lockFD)
        }

        // 2. Wait for parent PID to exit via kqueue(EVFILT_PROC, NOTE_EXIT) (timeout 10s).
        guard waitForProcessExit(pid: state.parentPID, timeoutSeconds: state.parentExitTimeoutSeconds) else {
            // Abort cleanly without mutating targetApp if parent failed to exit.
            return 15
        }

        // 3. Validate targetApp and stagedApp paths + parent writability (TOCTOU guard).
        let targetParent = targetURL.deletingLastPathComponent()

        var targetStat = stat()
        var stagedStat = stat()
        guard Darwin.lstat(targetURL.path, &targetStat) == 0,
              (targetStat.st_mode & S_IFMT) == S_IFDIR,
              Darwin.lstat(stagedURL.path, &stagedStat) == 0,
              (stagedStat.st_mode & S_IFMT) == S_IFDIR else {
            recoverPreSwapFailure(stageDirectoryPath: state.stageDirectoryPath, targetURL: targetURL, state: state)
            return 16
        }
        guard Darwin.access(targetParent.path, W_OK) == 0 else {
            // EACCES: leave target untouched and relaunch verified existing app!
            recoverPreSwapFailure(stageDirectoryPath: state.stageDirectoryPath, targetURL: targetURL, state: state)
            return 17
        }

        // Re-verify staged candidate right before swap.
        do {
            _ = try UpdateVerifier.verifyStandaloneBundle(
                at: stagedURL,
                expectedDesignatedRequirement: state.expectedDesignatedRequirement,
                expectedLeafCertSHA256: state.expectedLeafCertSHA256
            )
        } catch {
            recoverPreSwapFailure(stageDirectoryPath: state.stageDirectoryPath, targetURL: targetURL, state: state)
            return 18
        }

        // 4. Same-volume vs cross-volume preparation.
        var tempSiblingDir: URL?
        let swapSourceURL: URL
        if targetStat.st_dev == stagedStat.st_dev {
            swapSourceURL = stagedURL
        } else {
            let siblingDir = targetParent.appendingPathComponent(".AirCue-swap-\(UUID().uuidString)", isDirectory: true)
            do {
                try UpdateStorage.ensureSecureDirectory(siblingDir)
                tempSiblingDir = siblingDir
                let copyURL = siblingDir.appendingPathComponent(AutoUpdaterConstants.appBundleName, isDirectory: true)
                let copyRes = try UpdateVerifier.runCleanSubprocess(
                    executable: "/usr/bin/ditto",
                    arguments: [stagedURL.path, copyURL.path],
                    timeoutSeconds: 60.0
                )
                guard copyRes.exitCode == 0 else {
                    try? FileManager.default.removeItem(at: siblingDir)
                    recoverPreSwapFailure(stageDirectoryPath: state.stageDirectoryPath, targetURL: targetURL, state: state)
                    return 19
                }
                _ = try UpdateVerifier.verifyStandaloneBundle(
                    at: copyURL,
                    expectedDesignatedRequirement: state.expectedDesignatedRequirement,
                    expectedLeafCertSHA256: state.expectedLeafCertSHA256
                )
                try UpdateVerifier.stripQuarantineAttribute(at: copyURL)
                swapSourceURL = copyURL
            } catch {
                if let dir = tempSiblingDir {
                    try? FileManager.default.removeItem(at: dir)
                }
                recoverPreSwapFailure(stageDirectoryPath: state.stageDirectoryPath, targetURL: targetURL, state: state)
                return 20
            }
        }

        // 5. Atomic swap via Darwin.renamex_np(RENAME_SWAP).
        guard Darwin.renamex_np(swapSourceURL.path, targetURL.path, UInt32(RENAME_SWAP)) == 0 else {
            if let dir = tempSiblingDir {
                try? FileManager.default.removeItem(at: dir)
            }
            recoverPreSwapFailure(stageDirectoryPath: state.stageDirectoryPath, targetURL: targetURL, state: state)
            return 21
        }

        // Now targetURL holds the NEW app, and swapSourceURL holds the OLD app.
        // Preserve old app at Updates/rollback/AirCue-prev.app if on the same volume,
        // otherwise keep it in the target-volume 0700 sibling dir so rollback swap is guaranteed atomic.
        var rollbackAppURL = swapSourceURL
        var updatesStat = stat()
        if Darwin.lstat(storage.updatesDirectory.path, &updatesStat) == 0,
           updatesStat.st_dev == targetStat.st_dev {
            do {
                try UpdateStorage.ensureSecureDirectory(storage.rollbackDirectoryURL)
                let dst = storage.rollbackAppURL
                var existingPrevStat = stat()
                if Darwin.lstat(dst.path, &existingPrevStat) == 0 {
                    try? FileManager.default.removeItem(at: dst)
                }
                if Darwin.rename(swapSourceURL.path, dst.path) == 0 {
                    rollbackAppURL = dst
                }
            } catch {
                // Keep rollbackAppURL at swapSourceURL if moving to Updates/rollback fails.
            }
        }

        // Clear any stale receipts for candidateBuild before launching.
        let startedURL = storage.bootStartedURL(build: state.candidateBuild)
        let healthyURL = storage.bootHealthyURL(build: state.candidateBuild)
        let cleanQuitURL = storage.cleanQuitURL(build: state.candidateBuild)
        _ = Darwin.unlink(startedURL.path)
        _ = Darwin.unlink(healthyURL.path)
        _ = Darwin.unlink(cleanQuitURL.path)

        // 6. Launch updated targetApp with --post-update-verify <token>.
        let launchOK = launchApp(at: targetURL, arguments: [AutoUpdaterConstants.postUpdateVerifyFlag, state.verifyToken])
        var shouldRollback = !launchOK
        var launchedPID: pid_t?

        if launchOK {
            let outcome = monitorBootHealth(
                targetAppURL: targetURL,
                expectedToken: state.verifyToken,
                startedURL: startedURL,
                healthyURL: healthyURL,
                cleanQuitURL: cleanQuitURL,
                bootHealthTimeout: state.bootHealthTimeoutSeconds,
                parentPID: state.parentPID,
                observedPID: &launchedPID
            )
            switch outcome {
            case .healthy, .cleanQuit:
                shouldRollback = false
            case .crashedOrHung:
                shouldRollback = true
            }
        }

        if shouldRollback {
            if let pid = launchedPID, pid > 1 {
                terminateProcessGracefully(pid: pid)
            } else {
                // Terminate any hung pre-receipt instance of targetExec owned by current UID before RENAME_SWAP.
                let targetExecPath = AutoUpdaterIsolation.canonicalizePath(
                    targetURL.appendingPathComponent("Contents/MacOS/\(AutoUpdaterConstants.executableName)").path
                )
                let hungPIDs = findRunningPIDs(
                    atCanonicalPath: targetExecPath,
                    excluding: [Darwin.getpid(), state.parentPID]
                )
                for pid in hungPIDs {
                    terminateProcessGracefully(pid: pid)
                }
            }
            performOneShotRollback(
                state: state,
                storage: storage,
                targetURL: targetURL,
                rollbackAppURL: rollbackAppURL
            )
        }

        // Clean up transient artifacts after either healthy launch or completed one-shot rollback.
        _ = Darwin.unlink(startedURL.path)
        _ = Darwin.unlink(healthyURL.path)
        _ = Darwin.unlink(cleanQuitURL.path)
        if let dir = tempSiblingDir {
            try? FileManager.default.removeItem(at: dir)
        }
        let stageDirURL = URL(fileURLWithPath: state.stageDirectoryPath, isDirectory: true)
        let resolvedRollbackApp = AutoUpdaterIsolation.canonicalizePath(rollbackAppURL.path)
        if resolvedRollbackApp != resolvedStageDir && !resolvedRollbackApp.hasPrefix(resolvedStageDir + "/") {
            try? FileManager.default.removeItem(at: stageDirURL)
        }

        return 0
    }

    private static func recoverPreSwapFailure(
        stageDirectoryPath: String,
        targetURL: URL,
        state: HelperApplyState
    ) {
        let stageDirURL = URL(fileURLWithPath: stageDirectoryPath, isDirectory: true)
        try? FileManager.default.removeItem(at: stageDirURL)
        relaunchUntouchedTargetIfVerified(targetURL: targetURL, state: state)
    }

    private static func relaunchUntouchedTargetIfVerified(
        targetURL: URL,
        state: HelperApplyState
    ) {
        do {
            _ = try UpdateVerifier.verifyStandaloneBundle(
                at: targetURL,
                expectedDesignatedRequirement: state.expectedDesignatedRequirement,
                expectedLeafCertSHA256: state.expectedLeafCertSHA256
            )
        } catch {
            return
        }
        _ = launchApp(at: targetURL, arguments: [])
    }

    private static func terminateProcessGracefully(pid: pid_t) {
        guard pid > 1, Darwin.kill(pid, 0) == 0 else { return }
        _ = Darwin.kill(pid, SIGTERM)
        if !waitForProcessExit(pid: pid, timeoutSeconds: 2.0) {
            _ = Darwin.kill(pid, SIGKILL)
            _ = waitForProcessExit(pid: pid, timeoutSeconds: 2.0)
        }
    }

    private enum BootMonitorOutcome {
        case healthy
        case cleanQuit
        case crashedOrHung
    }

    private static func monitorBootHealth(
        targetAppURL: URL,
        expectedToken: String,
        startedURL: URL,
        healthyURL: URL,
        cleanQuitURL: URL,
        bootHealthTimeout: Double,
        parentPID: pid_t,
        observedPID: inout pid_t?
    ) -> BootMonitorOutcome {
        let storage = UpdateStorage(updatesDirectory: healthyURL.deletingLastPathComponent())
        let startTime = monotonicNow()
        let overallDeadline = startTime + max(1.0, bootHealthTimeout) + AutoUpdaterConstants.bootHealthGraceSeconds
        let earlyPresenceDeadline = startTime + min(max(1.0, bootHealthTimeout), AutoUpdaterConstants.earlyBootPresenceTimeoutSeconds)
        let targetExecPath = AutoUpdaterIsolation.canonicalizePath(
            targetAppURL.appendingPathComponent("Contents/MacOS/\(AutoUpdaterConstants.executableName)").path
        )

        var kq: Int32 = -1
        defer { if kq >= 0 { _ = Darwin.close(kq) } }

        func receiptMatches(_ url: URL) -> Bool {
            guard let receipt = storage.readReceipt(at: url) else { return false }
            return receipt.token == expectedToken
        }

        func cleanQuitExists() -> Bool {
            guard let receipt = storage.readReceipt(at: cleanQuitURL) else { return false }
            return receipt.token == expectedToken
        }

        while monotonicNow() < overallDeadline {
            if receiptMatches(healthyURL) {
                return .healthy
            }
            if cleanQuitExists() {
                return .cleanQuit
            }

            // Attach kqueue(EVFILT_PROC, NOTE_EXIT) as soon as new process reports its PID.
            if observedPID == nil, let started = storage.readReceipt(at: startedURL), started.token == expectedToken, started.pid > 0 {
                observedPID = started.pid
                kq = Darwin.kqueue()
                if kq >= 0 {
                    var change = kevent(
                        ident: UInt(started.pid),
                        filter: Int16(EVFILT_PROC),
                        flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
                        fflags: UInt32(NOTE_EXIT),
                        data: 0,
                        udata: nil
                    )
                    var immediate = timespec(tv_sec: 0, tv_nsec: 0)
                    var ev = kevent()
                    let rc = kevent(kq, &change, 1, &ev, 1, &immediate)
                    if (rc < 0 && errno == ESRCH) || (rc > 0 && ((ev.fflags & UInt32(NOTE_EXIT)) != 0 || (ev.flags & UInt16(EV_ERROR)) != 0)) {
                        usleep(150_000)
                        if receiptMatches(healthyURL) { return .healthy }
                        if cleanQuitExists() { return .cleanQuit }
                        return .crashedOrHung
                    }
                }
            }

            if kq >= 0, let pid = observedPID {
                var ev = kevent()
                var slice = timespec(tv_sec: 0, tv_nsec: 200_000_000) // 200ms
                let nev = kevent(kq, nil, 0, &ev, 1, &slice)
                if nev > 0 {
                    if (ev.fflags & UInt32(NOTE_EXIT)) != 0 || (ev.flags & UInt16(EV_ERROR)) != 0 {
                        // Brief grace for cleanQuit or bootHealthy atomic rename flush.
                        usleep(150_000)
                        if receiptMatches(healthyURL) { return .healthy }
                        if cleanQuitExists() { return .cleanQuit }
                        return .crashedOrHung
                    }
                } else if nev == 0 {
                    if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
                        usleep(150_000)
                        if receiptMatches(healthyURL) { return .healthy }
                        if cleanQuitExists() { return .cleanQuit }
                        return .crashedOrHung
                    }
                }
            } else {
                // Before bootStarted arrives (e.g., dyld crash), sleep briefly and check process presence.
                usleep(200_000)
                if monotonicNow() >= earlyPresenceDeadline && observedPID == nil {
                    if !isExecutableRunning(atCanonicalPath: targetExecPath, excluding: [Darwin.getpid(), parentPID]) {
                        if receiptMatches(healthyURL) { return .healthy }
                        if cleanQuitExists() { return .cleanQuit }
                        return .crashedOrHung
                    }
                }
            }
        }

        if receiptMatches(healthyURL) { return .healthy }
        if cleanQuitExists() { return .cleanQuit }
        return .crashedOrHung
    }

    private static func findRunningPIDs(
        atCanonicalPath expectedPath: String,
        excluding excludedPIDs: Set<pid_t>
    ) -> [pid_t] {
        let currentUID = Darwin.getuid()
        let byteCount = proc_listpids(UInt32(PROC_UID_ONLY), currentUID, nil, 0)
        guard byteCount > 0 else { return [] }
        let count = Int(byteCount) / MemoryLayout<pid_t>.size + 32
        var pids = [pid_t](repeating: 0, count: count)
        let actualBytes = proc_listpids(
            UInt32(PROC_UID_ONLY),
            currentUID,
            &pids,
            Int32(count * MemoryLayout<pid_t>.size)
        )
        guard actualBytes > 0 else { return [] }
        let actualCount = Int(actualBytes) / MemoryLayout<pid_t>.size
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        var matches: [pid_t] = []
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        for idx in 0..<actualCount {
            let pid = pids[idx]
            guard pid > 1, !excludedPIDs.contains(pid) else { continue }
            var bsdInfo = proc_bsdinfo()
            let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize)
            guard got == bsdSize, bsdInfo.pbi_uid == currentUID else { continue }
            let len = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            guard len > 0 else { continue }
            let procPath = AutoUpdaterIsolation.canonicalizePath(String(cString: pathBuf))
            if procPath == expectedPath {
                matches.append(pid)
            }
        }
        return matches
    }

    private static func isExecutableRunning(
        atCanonicalPath expectedPath: String,
        excluding excludedPIDs: Set<pid_t> = [Darwin.getpid()]
    ) -> Bool {
        !findRunningPIDs(atCanonicalPath: expectedPath, excluding: excludedPIDs).isEmpty
    }

    /// Strict one-shot rollback:
    /// 1. Atomically blacklist `(build, cdhash)` in `Updates/failedBuilds.json` (`0600`) FIRST.
    /// 2. Re-verify `rollbackAppURL` signature + leaf DER SHA-256.
    /// 3. Perform at most ONE `renamex_np(RENAME_SWAP)`.
    /// 4. Write `Updates/rollbackNotice.json` (`"新版本启动异常，已回退到 vX.Y.Z"`).
    /// 5. Relaunch known-good app WITHOUT `--post-update-verify` and WITHOUT another rollback watchdog.
    private static func performOneShotRollback(
        state: HelperApplyState,
        storage: UpdateStorage,
        targetURL: URL,
        rollbackAppURL: URL
    ) {
        // Step 1: Atomically blacklist FIRST so an infinite update loop is impossible.
        let failedRecord = FailedBuildRecord(
            build: state.candidateBuild,
            cdhash: state.candidateCDHash,
            version: state.candidateVersion,
            reason: "post-update-boot-failure",
            recordedAt: Date()
        )
        try? storage.recordFailedBuild(failedRecord)

        // Step 2: Re-verify known-good previous app before swapping back.
        do {
            _ = try UpdateVerifier.verifyStandaloneBundle(
                at: rollbackAppURL,
                expectedDesignatedRequirement: state.expectedDesignatedRequirement,
                expectedLeafCertSHA256: state.expectedLeafCertSHA256
            )
        } catch {
            return
        }

        // Step 3: Perform at most ONE atomic RENAME_SWAP rollback.
        guard Darwin.renamex_np(rollbackAppURL.path, targetURL.path, UInt32(RENAME_SWAP)) == 0 else {
            return
        }

        // Remove the broken build now sitting at rollbackAppURL.
        try? FileManager.default.removeItem(at: rollbackAppURL)

        // Step 4: Persist user-visible rollback notice for next launch.
        let notice = RollbackNoticeRecord(
            message: "新版本启动异常，已回退到 v\(state.previousVersion)",
            failedVersion: state.candidateVersion,
            failedBuild: state.candidateBuild,
            restoredVersion: state.previousVersion,
            restoredBuild: state.previousBuild,
            recordedAt: Date()
        )
        try? storage.writeRollbackNotice(notice)

        // Step 5: Relaunch known-good app cleanly WITHOUT another watchdog or verify flag.
        _ = launchApp(at: targetURL, arguments: [])
    }

    private static func launchApp(at appURL: URL, arguments: [String]) -> Bool {
        var openArgs = ["-n", appURL.path]
        if !arguments.isEmpty {
            openArgs.append("--args")
            openArgs.append(contentsOf: arguments)
        }
        guard let result = try? UpdateVerifier.runCleanSubprocess(
            executable: "/usr/bin/open",
            arguments: openArgs,
            timeoutSeconds: 15.0,
            environment: sanitizedUserEnvironment()
        ) else {
            return false
        }
        return result.exitCode == 0
    }
}

// MARK: - Main-App Controller (@MainActor ObservableObject)

@MainActor
final class AutoUpdater: ObservableObject {
    @Published private(set) var state: AutoUpdaterState = .idle

    static let shared = AutoUpdater()

    /// Wired by `Application.swift`:
    /// `!busy && !listening && pending == nil && !confirmCapsuleActive && !circlePickerActive && !popoverShown`
    var isIdlePredicate: (() -> Bool)?

    /// Configurable manifest URLs (GitHub Releases primary + optional HTTPS mirrors).
    var manifestURLs: [URL]

    private let storage: UpdateStorage
    private let transport: UpdateTransport
    private let eligibilityProvider: () -> AutoUpdaterEligibility
    private let runningBundleURLProvider: () -> URL
    private let runningExecutablePathProvider: () -> String
    private let runningVersionProvider: () -> (version: SemanticVersion, build: UInt64)
    private let runningSigningProvider: () -> RunningSigningStatus
    private let isDirectoryWritable: (String) -> Bool
    private let revealInFinder: @MainActor (URL) -> Void
    private let terminateApp: @MainActor () -> Void
    private let helperSpawner: (String, String, URL) throws -> pid_t
    private let initialDelaySeconds: TimeInterval
    private let periodicIntervalSeconds: TimeInterval
    private let bootHealthDurationSeconds: TimeInterval

    private var backgroundMonitorTask: Task<Void, Never>?
    private var activeOperationTask: Task<Void, Never>?
    private var bootHealthTask: Task<Void, Never>?
    private var activeStageDirectoryURL: URL?
    private var operationGeneration: UInt64 = 0
    private var isInstalling: Bool = false
    private var pendingVerifyToken: String?
    private var pendingVerifyBuild: UInt64?
    private var cleanQuitMarked: Bool = false
    private var bootHealthyWritten: Bool = false

    init(
        manifestURLs: [URL] = AutoUpdaterConstants.defaultManifestURLs,
        storage: UpdateStorage = UpdateStorage(),
        transport: UpdateTransport = HTTPSUpdateNetworkClient(),
        eligibilityProvider: @escaping () -> AutoUpdaterEligibility = { AutoUpdaterIsolation.evaluate() },
        runningBundleURLProvider: @escaping () -> URL = {
            URL(fileURLWithPath: AutoUpdaterIsolation.canonicalizePath(Bundle.main.bundlePath), isDirectory: true)
        },
        runningExecutablePathProvider: @escaping () -> String = {
            Bundle.main.executablePath ?? ""
        },
        runningVersionProvider: @escaping () -> (version: SemanticVersion, build: UInt64) = {
            AutoUpdater.readRunningBundleVersion()
        },
        runningSigningProvider: @escaping () -> RunningSigningStatus = {
            UpdateVerifier.inspectRunningAppSigning()
        },
        isDirectoryWritable: @escaping (String) -> Bool = { Darwin.access($0, W_OK) == 0 },
        revealInFinder: @escaping @MainActor (URL) -> Void = { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        },
        terminateApp: @escaping @MainActor () -> Void = {
            NSApp.terminate(nil)
        },
        helperSpawner: @escaping (String, String, URL) throws -> pid_t = { execPath, statePath, updatesDir in
            try AutoUpdateHelper.spawn(executablePath: execPath, stateFilePath: statePath, updatesDirectory: updatesDir)
        },
        initialDelaySeconds: TimeInterval = AutoUpdaterConstants.initialBackgroundDelaySeconds,
        periodicIntervalSeconds: TimeInterval = AutoUpdaterConstants.periodicCheckIntervalSeconds,
        bootHealthDurationSeconds: TimeInterval = AutoUpdaterConstants.bootHealthDurationSeconds
    ) {
        self.manifestURLs = manifestURLs
        self.storage = storage
        self.transport = transport
        self.eligibilityProvider = eligibilityProvider
        self.runningBundleURLProvider = runningBundleURLProvider
        self.runningExecutablePathProvider = runningExecutablePathProvider
        self.runningVersionProvider = runningVersionProvider
        self.runningSigningProvider = runningSigningProvider
        self.isDirectoryWritable = isDirectoryWritable
        self.revealInFinder = revealInFinder
        self.terminateApp = terminateApp
        self.helperSpawner = helperSpawner
        self.initialDelaySeconds = initialDelaySeconds
        self.periodicIntervalSeconds = periodicIntervalSeconds
        self.bootHealthDurationSeconds = bootHealthDurationSeconds
    }

    var eligibility: AutoUpdaterEligibility {
        eligibilityProvider()
    }

    var currentVersionString: String {
        runningVersionProvider().version.description
    }

    var currentBuildNumber: UInt64 {
        runningVersionProvider().build
    }

    private var blocksBackgroundCheck: Bool {
        switch state {
        case .checking, .downloading, .verifying, .readyToInstall, .rolledBackNotice, .disabled:
            return true
        case .idle, .upToDate, .available, .failed:
            return false
        }
    }

    // MARK: Background Monitoring (12s initial delay + 24h idle-only periodic check)

    func startBackgroundMonitoringIfEligible() {
        let status = eligibilityProvider()
        guard case .enabled = status else {
            if case .disabled(let reason) = status {
                state = .disabled(reason)
            }
            return
        }

        // Sweep any abandoned staging directories from prior interrupted runs when no staged update is active.
        if case .readyToInstall = state {
            // Keep active staged update directory intact.
        } else if activeStageDirectoryURL == nil {
            storage.cleanupAbandonedStageDirectories()
        }

        // Check for one-shot rollback notice written by helper on previous failed upgrade.
        if let notice = storage.loadAndConsumeRollbackNotice() {
            state = .rolledBackNotice(notice.message)
        }

        guard backgroundMonitorTask == nil else { return }

        let initialDelay = initialDelaySeconds
        let periodicInterval = periodicIntervalSeconds

        backgroundMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if initialDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(initialDelay * 1_000_000_000))
            }
            while !Task.isCancelled {
                await self.performBackgroundIdleCheck()
                guard !Task.isCancelled else { break }
                if periodicInterval > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(periodicInterval * 1_000_000_000))
                } else {
                    break
                }
            }
        }
    }

    func stopBackgroundMonitoring() {
        backgroundMonitorTask?.cancel()
        backgroundMonitorTask = nil
    }

    private func performBackgroundIdleCheck() async {
        guard case .enabled = eligibilityProvider() else { return }
        guard !blocksBackgroundCheck else { return }

        // Wait until app is completely idle (never interrupt voice/execution/confirmations/popover).
        var idleWaitAttempts = 0
        while !(isIdlePredicate?() ?? true) {
            guard !Task.isCancelled else { return }
            idleWaitAttempts += 1
            if idleWaitAttempts > 60 { return } // defer to next periodic window
            try? await Task.sleep(nanoseconds: UInt64(AutoUpdaterConstants.idleRetryIntervalSeconds * 1_000_000_000))
        }
        guard !Task.isCancelled else { return }
        guard case .enabled = eligibilityProvider(), !blocksBackgroundCheck else { return }

        let gen = operationGeneration
        await executeCheck(manual: false, generation: gen)
    }

    // MARK: Manual Check

    func checkForUpdatesManually() {
        let status = eligibilityProvider()
        guard case .enabled = status else {
            if case .disabled(let reason) = status {
                state = .disabled(reason)
            }
            return
        }
        switch state {
        case .checking, .downloading, .verifying:
            return
        default:
            break
        }
        activeOperationTask?.cancel()
        operationGeneration &+= 1
        let gen = operationGeneration
        activeOperationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeCheck(manual: true, generation: gen)
        }
    }

    private func executeCheck(manual: Bool, generation: UInt64) async {
        guard case .enabled = eligibilityProvider() else { return }
        guard generation == operationGeneration else { return }
        if !manual, blocksBackgroundCheck { return }
        if manual {
            state = .checking
        }
        let urls = manifestURLs
        let storage = self.storage
        let transport = self.transport
        let running = runningVersionProvider()
        let runningSigning = runningSigningProvider()

        do {
            let manifest = try await transport.fetchManifest(urls: urls, storage: storage)
            guard !Task.isCancelled, generation == operationGeneration else { return }
            if !manual, blocksBackgroundCheck { return }
            try manifest.validate()

            guard let candidateSemver = manifest.semanticVersion else {
                throw AutoUpdaterError.invalidManifest("版本号格式无效")
            }

            // Early leaf-certificate pin check against running signing identity (if signed).
            do {
                try UpdateVerifier.verifyManifestLeafPin(manifest: manifest, runningSigning: runningSigning)
            } catch {
                if manual {
                    state = .failed(error.localizedDescription)
                }
                return
            }

            if let minOS = SemanticVersion.parseOSVersion(manifest.minOS),
               !ProcessInfo.processInfo.isOperatingSystemAtLeast(minOS) {
                if manual {
                    state = .failed(AutoUpdaterError.unsupportedOS(required: manifest.minOS).localizedDescription)
                }
                return
            }

            let failedBuilds = storage.loadFailedBuilds()
            let isBlacklisted = UpdateStorage.isBuildBlacklisted(
                build: manifest.build,
                cdhash: manifest.signing.expectedCDHash(for: AutoUpdaterConstants.hostArch),
                in: failedBuilds
            )
            let isStrictUpgrade = manifest.build > running.build && candidateSemver >= running.version

            if isStrictUpgrade && !isBlacklisted {
                state = .available(manifest)
            } else if manual {
                state = .upToDate
            }
        } catch {
            if error is CancellationError || Task.isCancelled { return }
            guard generation == operationGeneration else { return }
            if manual {
                state = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: Download & Cryptographic Staging

    func downloadAndStage(_ manifest: UpdateManifest) {
        let status = eligibilityProvider()
        guard case .enabled = status else {
            if case .disabled(let reason) = status {
                state = .disabled(reason)
            }
            return
        }

        activeOperationTask?.cancel()
        operationGeneration &+= 1
        let gen = operationGeneration

        let runningSigning = runningSigningProvider()
        do {
            try manifest.validate()
            try UpdateVerifier.verifyManifestLeafPin(manifest: manifest, runningSigning: runningSigning)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }

        state = .downloading(version: manifest.version, progress: 0.0)

        let storage = self.storage
        let transport = self.transport
        let runningAppURL = runningBundleURLProvider()
        let running = runningVersionProvider()

        activeOperationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var createdStageDir: URL?
            do {
                let stageDir = try storage.createStageDirectory()
                createdStageDir = stageDir
                guard !Task.isCancelled, gen == self.operationGeneration else {
                    try? FileManager.default.removeItem(at: stageDir)
                    return
                }
                self.activeStageDirectoryURL = stageDir
                let zipURL = stageDir.appendingPathComponent("AirCue-update.zip")

                try await transport.downloadArchive(manifest: manifest, destinationZipURL: zipURL) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, gen == self.operationGeneration else { return }
                        if case .downloading(let ver, _) = self.state, ver == manifest.version {
                            self.state = .downloading(version: ver, progress: max(0.0, min(1.0, progress)))
                        }
                    }
                }
                guard !Task.isCancelled, gen == self.operationGeneration else {
                    try? FileManager.default.removeItem(at: stageDir)
                    return
                }

                self.state = .verifying(version: manifest.version)

                let staged = try await Task.detached(priority: .userInitiated) {
                    try UpdateVerifier.verifyAndStage(
                        zipURL: zipURL,
                        stageDirectory: stageDir,
                        manifest: manifest,
                        runningAppURL: runningAppURL,
                        runningVersion: running.version,
                        runningBuild: running.build,
                        storage: storage,
                        runningSigningOverride: runningSigning
                    )
                }.value

                guard !Task.isCancelled, gen == self.operationGeneration else {
                    try? FileManager.default.removeItem(at: stageDir)
                    return
                }

                storage.cleanupAbandonedStageDirectories(keeping: stageDir.path)
                self.activeStageDirectoryURL = nil
                self.state = .readyToInstall(staged)
            } catch {
                if let dir = createdStageDir {
                    try? FileManager.default.removeItem(at: dir)
                }
                if gen == self.operationGeneration {
                    self.activeStageDirectoryURL = nil
                }
                if error is CancellationError || Task.isCancelled || gen != self.operationGeneration {
                    if gen == self.operationGeneration {
                        switch self.state {
                        case .downloading, .verifying:
                            self.state = .idle
                        default:
                            break
                        }
                    }
                    return
                }
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    func cancelDownload() {
        operationGeneration &+= 1
        activeOperationTask?.cancel()
        activeOperationTask = nil
        // Do NOT delete activeStageDirectoryURL synchronously while detached ditto/codesign may still be reading it;
        // the cancelled downloadAndStage task cleans up createdStageDir once Task.detached settles.
        activeStageDirectoryURL = nil
        switch state {
        case .downloading, .verifying, .checking:
            state = .idle
        default:
            break
        }
    }

    // MARK: Install Staged Update & Relaunch

    @discardableResult
    func installStagedUpdateAndRelaunch(flushWAL: () -> Void) -> Bool {
        guard !isInstalling else { return false }
        let status = eligibilityProvider()
        guard case .enabled = status else {
            if case .disabled(let reason) = status {
                state = .disabled(reason)
            }
            return false
        }
        guard case .readyToInstall(let staged) = state else {
            return false
        }

        let targetAppURL = runningBundleURLProvider()
        let targetParentPath = targetAppURL.deletingLastPathComponent().path

        // Check parent writability up front: if EACCES, never terminate the running app; reveal staged app in Finder.
        guard isDirectoryWritable(targetParentPath) else {
            let stagedAppURL = URL(fileURLWithPath: staged.stagedAppPath, isDirectory: true)
            revealInFinder(stagedAppURL)
            state = .failed(
                AutoUpdaterError.targetNotWritable(
                    targetPath: targetAppURL.path,
                    stagedPath: staged.stagedAppPath
                ).localizedDescription
            )
            return false
        }

        guard case .signed(let runningDR, let runningLeafSHA256) = runningSigningProvider() else {
            state = .failed(AutoUpdaterError.unsignedOrAdHoc("当前应用签名状态异常").localizedDescription)
            return false
        }

        isInstalling = true

        let running = runningVersionProvider()
        let verifyToken = Self.generateVerifyToken()
        let helperState = HelperApplyState(
            parentPID: Darwin.getpid(),
            targetAppPath: targetAppURL.path,
            stagedAppPath: staged.stagedAppPath,
            stageDirectoryPath: staged.stageDirectoryPath,
            updatesDirectoryPath: storage.updatesDirectory.path,
            expectedLeafCertSHA256: runningLeafSHA256,
            expectedDesignatedRequirement: runningDR,
            previousVersion: running.version.description,
            previousBuild: running.build,
            candidateVersion: staged.candidateVersion,
            candidateBuild: staged.candidateBuild,
            candidateCDHash: staged.candidateCDHash,
            verifyToken: verifyToken,
            parentExitTimeoutSeconds: AutoUpdaterConstants.helperParentExitTimeoutSeconds,
            bootHealthTimeoutSeconds: bootHealthDurationSeconds
        )

        let stateURL = storage.helperStateURL(id: UUID().uuidString)
        do {
            let encoded = try UpdateStorage.makeEncoder().encode(helperState)
            try UpdateStorage.writePrivateFile(encoded, to: stateURL)
            let execPath = runningExecutablePathProvider()
            _ = try helperSpawner(execPath, stateURL.path, storage.updatesDirectory)
        } catch {
            isInstalling = false
            _ = Darwin.unlink(stateURL.path)
            state = .failed(error.localizedDescription)
            return false
        }

        // Flush/checkpoint SQLite WAL cleanly before terminating so helper swaps after parent exit.
        flushWAL()
        terminateApp()
        return true
    }

    // MARK: Post-Update Boot Health & Clean Quit Receipts

    func scheduleBootHealthReceiptIfNeeded(arguments: [String] = CommandLine.arguments) {
        guard let token = Self.extractPostUpdateVerifyToken(from: arguments) else {
            return
        }
        guard case .enabled = eligibilityProvider() else {
            return
        }

        let running = runningVersionProvider()
        pendingVerifyToken = token
        pendingVerifyBuild = running.build
        cleanQuitMarked = false
        bootHealthyWritten = false

        let startedReceipt = BootReceiptRecord(
            build: running.build,
            version: running.version.description,
            token: token,
            pid: Darwin.getpid(),
            recordedAt: Date()
        )
        try? storage.writeReceipt(startedReceipt, to: storage.bootStartedURL(build: running.build))

        bootHealthTask?.cancel()
        let duration = bootHealthDurationSeconds
        let storage = self.storage
        bootHealthTask = Task { @MainActor [weak self] in
            if duration > 0 {
                try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            }
            guard let self, !Task.isCancelled, !self.cleanQuitMarked else { return }
            let healthyReceipt = BootReceiptRecord(
                build: running.build,
                version: running.version.description,
                token: token,
                pid: Darwin.getpid(),
                recordedAt: Date()
            )
            try? storage.writeReceipt(healthyReceipt, to: storage.bootHealthyURL(build: running.build))
            self.bootHealthyWritten = true
            self.pendingVerifyToken = nil
            self.pendingVerifyBuild = nil
        }
    }

    func markCleanQuit() {
        guard !bootHealthyWritten else { return }
        cleanQuitMarked = true
        bootHealthTask?.cancel()
        bootHealthTask = nil

        let token = pendingVerifyToken ?? Self.extractPostUpdateVerifyToken(from: CommandLine.arguments)
        guard let token else { return }
        guard case .enabled = eligibilityProvider() else { return }

        let running = runningVersionProvider()
        let build = pendingVerifyBuild ?? running.build
        let receipt = BootReceiptRecord(
            build: build,
            version: running.version.description,
            token: token,
            pid: Darwin.getpid(),
            recordedAt: Date()
        )
        try? storage.writeReceipt(receipt, to: storage.cleanQuitURL(build: build))
        pendingVerifyToken = nil
        pendingVerifyBuild = nil
    }

    func dismissNotice() {
        switch state {
        case .rolledBackNotice, .failed, .upToDate:
            state = .idle
        default:
            break
        }
    }

    // MARK: Internal Helpers

    nonisolated static func extractPostUpdateVerifyToken(from arguments: [String]) -> String? {
        guard let idx = arguments.firstIndex(of: AutoUpdaterConstants.postUpdateVerifyFlag),
              idx + 1 < arguments.count else {
            return nil
        }
        let token = arguments[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    nonisolated static func readRunningBundleVersion(bundle: Bundle = .main) -> (version: SemanticVersion, build: UInt64) {
        let shortStr = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
        let buildStr = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
        let version = SemanticVersion(shortStr) ?? SemanticVersion(major: 0, minor: 0, patch: 0)
        let build = UInt64(buildStr.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        return (version, build)
    }

    private static func generateVerifyToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return UpdateVerifier.dataToHex(Data(bytes))
    }
}
