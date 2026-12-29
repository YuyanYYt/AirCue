import AppKit
import CryptoKit
import Darwin
import Foundation
import Security

/// Direct binding to BSD `flock(2)` because Darwin's `struct flock` shadows the C function in Swift.
@_silgen_name("flock")
private func bsdFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Native macOS Sign-in-with-ChatGPT (SIWC) OAuth 2.0 + PKCE + Dynamic Agent Registration + JWKS RS256 engine.
/// Zero external dependencies; isolated 0600 local storage with cross-process non-blocking flock;
/// dedicated ephemeral URLSession with strict host allowlist and redirect blocking.
final class ChatGPTSubscriptionManager: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {

    // MARK: - Official Hard-Pinned SIWC Constants

    static let issuer = "https://auth.openai.com"
    static let authorizeURL = "https://auth.openai.com/api/accounts/authorize"
    static let tokenURL = "https://auth.openai.com/api/accounts/oauth/token"
    static let revokeURL = "https://auth.openai.com/api/accounts/oauth/revoke"
    static let jwksURL = "https://auth.openai.com/.well-known/jwks.json"
    static let resource = "https://api.openai.com/v1"
    static let responsesURL = "https://api.openai.com/v1/responses"
    static let modelsURL = "https://api.openai.com/v1/models"
    static let directScope = "chatgpt.tokens.use.direct"
    static let scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    static let newcomerClientID = "dynamic_agent_client"
    static let appNameHint = "AirCue"
    static let callbackPath = "/auth/callback"
    static let usageURL = "https://chatgpt.com/settings/usage"
    static let soonSeconds: Int64 = 600
    static let lastSeconds: Int64 = 30

    static let sessionFileName = "chatgpt_siwc.json"
    static let lockFileName = "chatgpt_siwc.lock"
    static let respondJSONToolName = "respond_json"

    static let forbiddenResponsesKeys: [String] = [
        "background",
        "conversation",
        "max_output_tokens",
        "max_tokens",
        "max_tool_calls",
        "metadata",
        "previous_response_id",
        "prompt_cache_retention",
        "temperature",
        "top_p",
        "truncation",
        "user",
        "response_format",
        "thinking",
        "text",
        "stream_options",
        "logprobs",
        "top_logprobs",
        "include"
    ]

    static let respondJSONTool: [String: Any] = [
        "type": "function",
        "name": respondJSONToolName,
        "description": "Return the structured JSON response object as a JSON-encoded string.",
        "parameters": [
            "type": "object",
            "properties": [
                "json": [
                    "type": "string",
                    "description": "Valid JSON object string matching the requested output schema."
                ]
            ],
            "required": ["json"],
            "additionalProperties": false
        ] as [String: Any]
    ]

    private static let maxHTTPBodyBytes = 2 * 1024 * 1024
    private static let maxSessionFileBytes = 1 * 1024 * 1024
    private static let lockPollAttempts = 400
    private static let lockPollIntervalMs = 50
    private static let loginTimeoutSeconds: Int = 900
    private static let jwtPattern = "eyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}(?:\\.[A-Za-z0-9_-]*)?"
    private static let jwtRegex: NSRegularExpression = {
        // Constant valid regex; never fails.
        try! NSRegularExpression(pattern: jwtPattern, options: [])
    }()

    // MARK: - Public Data Types (All Redacted for Zero Token Leakage)

    struct SavedSession: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        var host: String
        var client: String
        var subject: String
        var email: String
        var scopes: [String]
        var access: String
        var refresh: String
        var until: Int64
        var renewFrom: Int64

        init(
            host: String = "",
            client: String = "",
            subject: String = "",
            email: String = "",
            scopes: [String] = [],
            access: String = "",
            refresh: String = "",
            until: Int64 = 0,
            renewFrom: Int64 = 0
        ) {
            self.host = host
            self.client = client
            self.subject = subject
            self.email = email
            self.scopes = scopes
            self.access = access
            self.refresh = refresh
            self.until = until
            self.renewFrom = renewFrom
        }

        enum CodingKeys: String, CodingKey {
            case host, client, subject, email, scopes, access, refresh, until, renewFrom
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
            self.client = try c.decodeIfPresent(String.self, forKey: .client) ?? ""
            self.subject = try c.decodeIfPresent(String.self, forKey: .subject) ?? ""
            self.email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
            self.scopes = try c.decodeIfPresent([String].self, forKey: .scopes) ?? []
            self.access = try c.decodeIfPresent(String.self, forKey: .access) ?? ""
            self.refresh = try c.decodeIfPresent(String.self, forKey: .refresh) ?? ""
            self.until = try c.decodeIfPresent(Int64.self, forKey: .until) ?? 0
            self.renewFrom = try c.decodeIfPresent(Int64.self, forKey: .renewFrom) ?? 0
        }

        var isSignedIn: Bool { !refresh.isEmpty }
        var hasDirectScope: Bool { scopes.contains(ChatGPTSubscriptionManager.directScope) }

        func remainingSeconds(now: Int64 = ChatGPTSubscriptionManager.unixNow()) -> Int64 {
            access.isEmpty ? 0 : (until - now)
        }

        /// Clears active credentials and account PII while preserving `host` and `client` registration ID.
        mutating func signOut() {
            subject = ""
            email = ""
            scopes = []
            access = ""
            refresh = ""
            until = 0
            renewFrom = 0
        }

        /// Atomically validates and applies a token endpoint JSON response; leaves `self` untouched on any error.
        mutating func applyTokenResponse(
            _ json: [String: Any],
            now: Int64 = ChatGPTSubscriptionManager.unixNow()
        ) throws {
            guard let accessToken = json["access_token"] as? String, !accessToken.isEmpty,
                  let refreshToken = json["refresh_token"] as? String, !refreshToken.isEmpty,
                  let expiresIn = ChatGPTSubscriptionManager.jsonInt64(json["expires_in"]), expiresIn > 0 else {
                throw DiveError("登录服务返回的内容不完整。")
            }
            guard !accessToken.contains(where: { $0.isWhitespace || $0.isNewline }),
                  !refreshToken.contains(where: { $0.isWhitespace || $0.isNewline }) else {
                throw DiveError("登录服务返回的凭据含有无效字符。")
            }
            guard let tokenType = json["token_type"] as? String,
                  tokenType.lowercased() == "bearer" else {
                throw DiveError("登录服务返回了未知的凭据类型。")
            }
            let parsedScopes: [String]?
            if let scopeString = json["scope"] as? String, !scopeString.isEmpty {
                parsedScopes = scopeString.split(whereSeparator: \.isWhitespace).map(String.init)
            } else {
                parsedScopes = nil
            }
            let parsedRenewFrom = ChatGPTSubscriptionManager.parseEarliestRefreshAt(json["earliest_refresh_at"]) ?? 0

            if let parsedScopes {
                self.scopes = parsedScopes
            }
            self.renewFrom = parsedRenewFrom
            self.access = accessToken
            self.refresh = refreshToken
            let (untilSum, untilOverflow) = now.addingReportingOverflow(expiresIn)
            self.until = untilOverflow ? Int64.max : untilSum
        }

        var description: String {
            "SavedSession(signedIn: \(isSignedIn), hasClient: \(!client.isEmpty), hasDirectScope: \(hasDirectScope), scopesCount: \(scopes.count), until: \(until))"
        }

        var debugDescription: String { description }
    }

    struct Status: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let signedIn: Bool
        let hasDirectScope: Bool
        let email: String
        let stoppedReason: String?
        let isAuthenticating: Bool

        var ready: Bool {
            signedIn && hasDirectScope && stoppedReason == nil
        }

        var description: String {
            "ChatGPTSubscriptionStatus(signedIn: \(signedIn), hasDirectScope: \(hasDirectScope), ready: \(ready), isAuthenticating: \(isAuthenticating), halted: \(stoppedReason != nil))"
        }

        var debugDescription: String { description }
    }

    struct LoginAttempt: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let state: String
        let nonce: String
        let codeVerifier: String

        init(state: String, nonce: String, codeVerifier: String) {
            self.state = state
            self.nonce = nonce
            self.codeVerifier = codeVerifier
        }

        static func generate() throws -> LoginAttempt {
            try LoginAttempt(
                state: ChatGPTSubscriptionManager.randomBase64URL(byteCount: 32),
                nonce: ChatGPTSubscriptionManager.randomBase64URL(byteCount: 32),
                codeVerifier: ChatGPTSubscriptionManager.randomBase64URL(byteCount: 32)
            )
        }

        var description: String { "LoginAttempt(redacted)" }
        var debugDescription: String { "LoginAttempt(redacted)" }
    }

    struct SIWCTrouble: Equatable, Sendable {
        let code: String
        let param: String
        let text: String
    }

    struct SIWCModelEntry: Equatable, Hashable, Sendable {
        let slug: String
        let displayName: String

        var discoveredModel: DiscoveredModel {
            DiscoveredModel(id: slug, capability: DiscoveredModel.classify(slug))
        }
    }

    struct VerifiedIDToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let subject: String
        let email: String
        let issuer: String
        let expiresAt: Int64
        let issuedAt: Int64

        var description: String {
            "VerifiedIDToken(hasSubject: \(!subject.isEmpty), hasEmail: \(!email.isEmpty), expiresAt: \(expiresAt))"
        }

        var debugDescription: String { description }
    }

    enum CallbackParseResult: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case ignored(String)
        case failed(String)
        case code(code: String, clientID: String)

        var description: String {
            switch self {
            case .ignored(let reason):
                return "CallbackParseResult.ignored(\(reason))"
            case .failed(let reason):
                return "CallbackParseResult.failed(\(reason))"
            case .code(_, let clientID):
                return "CallbackParseResult.code(code: <redacted>, hasClientID: \(!clientID.isEmpty))"
            }
        }

        var debugDescription: String { description }
    }

    enum RefusalResolution: Equatable, Sendable {
        case retry
        case notHandled
    }

    // MARK: - Singleton & Testing Factory

    static let shared = ChatGPTSubscriptionManager()

    static func makeTestingManager(
        directory: URL,
        tokenEndpoint: URL? = nil,
        jwksEndpoint: URL? = nil,
        modelsEndpoint: URL? = nil,
        revokeEndpoint: URL? = nil
    ) -> ChatGPTSubscriptionManager {
        let mgr = ChatGPTSubscriptionManager(
            directory: directory,
            tokenEndpoint: tokenEndpoint,
            jwksEndpoint: jwksEndpoint,
            modelsEndpoint: modelsEndpoint,
            revokeEndpoint: revokeEndpoint
        )
        return mgr
    }

    // MARK: - Synchronized Internal State

    private let lock = NSLock()
    private let httpSession: URLSession
    private let coordinator = RenewalCoordinator()

    private var customDirectory: URL?
    private var _overrideTokenEndpointForTesting: URL?
    private var _overrideJWKSEndpointForTesting: URL?
    private var _overrideModelsEndpointForTesting: URL?
    private var _overrideResponsesEndpointForTesting: URL?
    private var _overrideRevokeEndpointForTesting: URL?
    private var _browserOpenerForTesting: (@Sendable (URL) -> Void)?

    private var saved = SavedSession()
    private var hasLoadedDisk = false
    private var stoppedReason: String?
    private var plainTier = false
    private var plainReasoning = false

    private var activeLoginID: UUID?
    private var activeLoginServer: LoopbackCallbackServer?

    init(
        directory: URL? = nil,
        tokenEndpoint: URL? = nil,
        jwksEndpoint: URL? = nil,
        modelsEndpoint: URL? = nil,
        revokeEndpoint: URL? = nil
    ) {
        self.customDirectory = directory
        self._overrideTokenEndpointForTesting = tokenEndpoint
        self._overrideJWKSEndpointForTesting = jwksEndpoint
        self._overrideModelsEndpointForTesting = modelsEndpoint
        self._overrideRevokeEndpointForTesting = revokeEndpoint
        self.httpSession = Self.makeEphemeralSession()
    }

    deinit {
        activeLoginServer?.cancel()
        httpSession.invalidateAndCancel()
    }

    var description: String {
        "ChatGPTSubscriptionManager(\(currentStatus.description))"
    }

    var debugDescription: String { description }

    // MARK: - Testing Hooks

    var overrideTokenEndpointForTesting: URL? {
        get { lock.withLock { _overrideTokenEndpointForTesting } }
        set { lock.withLock { _overrideTokenEndpointForTesting = newValue } }
    }

    var overrideJWKSEndpointForTesting: URL? {
        get { lock.withLock { _overrideJWKSEndpointForTesting } }
        set { lock.withLock { _overrideJWKSEndpointForTesting = newValue } }
    }

    var overrideModelsEndpointForTesting: URL? {
        get { lock.withLock { _overrideModelsEndpointForTesting } }
        set { lock.withLock { _overrideModelsEndpointForTesting = newValue } }
    }

    var overrideResponsesEndpointForTesting: URL? {
        get { lock.withLock { _overrideResponsesEndpointForTesting } }
        set { lock.withLock { _overrideResponsesEndpointForTesting = newValue } }
    }

    var overrideRevokeEndpointForTesting: URL? {
        get { lock.withLock { _overrideRevokeEndpointForTesting } }
        set { lock.withLock { _overrideRevokeEndpointForTesting = newValue } }
    }

    func setBrowserOpenerForTesting(_ handler: (@Sendable (URL) -> Void)?) {
        lock.withLock { _browserOpenerForTesting = handler }
    }

    func setDirectoryForTesting(_ dir: URL?) {
        lock.withLock {
            customDirectory = dir
            saved = SavedSession()
            hasLoadedDisk = false
            stoppedReason = nil
            plainTier = false
            plainReasoning = false
        }
    }

    static func setDirectoryForTesting(_ dir: URL?) {
        shared.setDirectoryForTesting(dir)
    }

    // MARK: - Dedicated Ephemeral URLSession & Host Allowlist

    private static func makeEphemeralSession() -> URLSession {
        let conf = URLSessionConfiguration.ephemeral
        conf.urlCache = nil
        conf.httpCookieStorage = nil
        conf.urlCredentialStorage = nil
        conf.timeoutIntervalForRequest = 20
        conf.timeoutIntervalForResource = 30
        return URLSession(configuration: conf, delegate: StopRedirects(), delegateQueue: nil)
    }

    static func isAllowedInferenceURL(_ url: URL) -> Bool {
        isStrictlyAllowedHTTPS(url, expectedHost: "api.openai.com")
    }

    static func isAllowedAuthURL(_ url: URL) -> Bool {
        isStrictlyAllowedHTTPS(url, expectedHost: "auth.openai.com")
    }

    private static func isStrictlyAllowedHTTPS(_ url: URL, expectedHost: String) -> Bool {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return false
        }
        guard url.scheme?.lowercased() == "https",
              comps.scheme?.lowercased() == "https",
              url.host?.lowercased() == expectedHost,
              comps.host?.lowercased() == expectedHost,
              (url.port == nil || url.port == 443),
              (comps.port == nil || comps.port == 443),
              url.user == nil,
              url.password == nil,
              comps.user == nil,
              comps.password == nil,
              comps.percentEncodedUser == nil,
              comps.percentEncodedPassword == nil else {
            return false
        }
        return true
    }

    private static func isLoopbackTestURL(_ url: URL) -> Bool {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return false
        }
        let scheme = comps.scheme?.lowercased()
        guard (scheme == "http" || scheme == "https"),
              url.host == "127.0.0.1",
              comps.host == "127.0.0.1",
              url.user == nil,
              url.password == nil,
              comps.user == nil,
              comps.password == nil,
              comps.percentEncodedUser == nil,
              comps.percentEncodedPassword == nil else {
            return false
        }
        return true
    }

    private func resolveAuthEndpoint(defaultURLString: String, testOverride: URL?) throws -> URL {
        if let override = testOverride {
            guard Self.isLoopbackTestURL(override) else {
                throw DiveError("测试认证地址仅允许使用 127.0.0.1 本地回环。")
            }
            return override
        }
        guard let url = URL(string: defaultURLString), Self.isAllowedAuthURL(url) else {
            throw DiveError("认证服务地址不受信任。")
        }
        return url
    }

    private func resolveInferenceEndpoint(defaultURLString: String, testOverride: URL?) throws -> URL {
        if let override = testOverride {
            guard Self.isLoopbackTestURL(override) else {
                throw DiveError("测试推理地址仅允许使用 127.0.0.1 本地回环。")
            }
            return override
        }
        guard let url = URL(string: defaultURLString), Self.isAllowedInferenceURL(url) else {
            throw DiveError("推理服务地址不受信任。")
        }
        return url
    }

    func resolvedResponsesEndpoint() throws -> URL {
        try resolveInferenceEndpoint(
            defaultURLString: Self.responsesURL,
            testOverride: overrideResponsesEndpointForTesting
        )
    }

    // MARK: - Sync Status Snapshot, Halt Control & Redaction

    var currentStatus: Status {
        ensureLoadedFromDiskIfNeeded()
        return lock.withLock { buildStatusLocked() }
    }

    var isSignedInAndAuthorized: Bool {
        let st = currentStatus
        return st.signedIn && st.hasDirectScope
    }

    @discardableResult
    func reloadFromDisk() -> Status {
        let dir = activeDirectory()
        let loaded = (try? Self.loadSessionFromDisk(in: dir)) ?? nil
        return lock.withLock {
            saved = loaded ?? SavedSession()
            hasLoadedDisk = true
            return buildStatusLocked()
        }
    }

    /// Clears transient halted state when the user initiates a new task or retries.
    func resetHalt() {
        lock.withLock {
            stoppedReason = nil
        }
    }

    func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let (access, refresh) = lock.withLock { (saved.access, saved.refresh) }
        var out = text
        if !access.isEmpty {
            out = out.replacingOccurrences(of: "Bearer \(access)", with: "[token]")
            out = out.replacingOccurrences(of: access, with: "[token]")
        }
        if !refresh.isEmpty {
            out = out.replacingOccurrences(of: refresh, with: "[token]")
        }
        let fullRange = NSRange(out.startIndex..<out.endIndex, in: out)
        out = Self.jwtRegex.stringByReplacingMatches(in: out, options: [], range: fullRange, withTemplate: "[token]")
        return out
    }

    private func ensureLoadedFromDiskIfNeeded() {
        let needsLoad = lock.withLock { !hasLoadedDisk }
        guard needsLoad else { return }
        let dir = activeDirectory()
        let loaded = (try? Self.loadSessionFromDisk(in: dir)) ?? nil
        lock.withLock {
            if !hasLoadedDisk {
                saved = loaded ?? SavedSession()
                hasLoadedDisk = true
            }
        }
    }

    private func buildStatusLocked() -> Status {
        let signedIn = saved.isSignedIn
        return Status(
            signedIn: signedIn,
            hasDirectScope: signedIn && saved.hasDirectScope,
            email: signedIn ? saved.email : "",
            stoppedReason: stoppedReason,
            isAuthenticating: activeLoginServer != nil
        )
    }

    private func halt(_ reason: String) {
        lock.withLock {
            if stoppedReason == nil {
                stoppedReason = reason
            }
        }
    }

    private func activeDirectory() -> URL {
        lock.withLock { customDirectory ?? LocalFiles.defaultDirectory }
    }

    fileprivate func hasSufficientToken(excluding badToken: String, minRemaining: Int64) -> Bool {
        lock.withLock {
            if stoppedReason != nil { return false }
            guard saved.isSignedIn, !saved.access.isEmpty else { return false }
            if !badToken.isEmpty && saved.access == badToken { return false }
            return saved.remainingSeconds() >= minRemaining
        }
    }

    // MARK: - Bearer Token Lifecycle & Actor-Coalesced Renewal

    func bearerHeaderValue() async throws -> String {
        ensureLoadedFromDiskIfNeeded()

        let snapshot: (stopped: String?, signedIn: Bool, hasDirect: Bool, left: Int64, renewFrom: Int64) = lock.withLock {
            (stoppedReason, saved.isSignedIn, saved.hasDirectScope, saved.remainingSeconds(), saved.renewFrom)
        }
        if let why = snapshot.stopped {
            throw DiveError(why)
        }
        guard snapshot.signedIn else {
            throw DiveError("未登录 ChatGPT，请先登录。")
        }
        guard snapshot.hasDirect else {
            throw DiveError("登录时未授权使用 ChatGPT 订阅，请重新登录并在网页上同意。")
        }

        if snapshot.left < Self.lastSeconds {
            try await coordinator.renew(badToken: "", enoughSeconds: Self.lastSeconds, manager: self)
        } else if snapshot.left < Self.soonSeconds && Self.unixNow() >= snapshot.renewFrom {
            let mgr = self
            Task {
                await mgr.coordinator.renewQuietly(manager: mgr)
            }
        }

        let (stoppedAfter, access) = lock.withLock { (stoppedReason, saved.access) }
        if let why = stoppedAfter {
            throw DiveError(why)
        }
        guard !access.isEmpty,
              !access.contains(where: { $0.isWhitespace || $0.isNewline }),
              !access.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw DiveError("ChatGPT 凭据无效，请重新登录。")
        }
        return "Bearer \(access)"
    }

    fileprivate func performLockedRefresh(badToken: String, enoughSeconds: Int64) async throws {
        if let why = lock.withLock({ stoppedReason }) {
            throw DiveError(why)
        }
        if hasSufficientToken(excluding: badToken, minRemaining: enoughSeconds) {
            return
        }

        let dir = activeDirectory()
        try await Self.withFileLock(in: dir) {
            if let why = self.lock.withLock({ self.stoppedReason }) {
                throw DiveError(why)
            }
            guard var diskSession = try Self.loadSessionFromDisk(in: dir) else {
                self.lock.withLock {
                    self.saved = SavedSession()
                    self.hasLoadedDisk = true
                }
                throw DiveError("ChatGPT 登录信息不存在，请重新登录。")
            }

            let diskGood = !diskSession.access.isEmpty
                && diskSession.remainingSeconds() >= enoughSeconds
                && (badToken.isEmpty || diskSession.access != badToken)
            if diskGood {
                self.lock.withLock {
                    self.saved = diskSession
                    self.hasLoadedDisk = true
                }
                return
            }

            guard diskSession.isSignedIn else {
                self.lock.withLock {
                    self.saved = diskSession
                    self.hasLoadedDisk = true
                }
                throw DiveError("已退出 ChatGPT 登录，请重新登录。")
            }
            guard !diskSession.client.isEmpty else {
                throw DiveError("ChatGPT 客户端注册信息缺失，请重新登录。")
            }

            let endpoint = try self.resolveAuthEndpoint(
                defaultURLString: Self.tokenURL,
                testOverride: self.overrideTokenEndpointForTesting
            )
            let form: [(String, String)] = [
                ("grant_type", "refresh_token"),
                ("client_id", diskSession.client),
                ("refresh_token", diskSession.refresh),
                ("resource", Self.resource)
            ]
            let (statusCode, data) = try await self.postForm(url: endpoint, form: form)
            if !(200..<300).contains(statusCode) {
                let trouble = Self.parseTrouble(from: data)
                if Self.isSignedOutCode(trouble.code) {
                    diskSession.signOut()
                    try Self.saveSessionAtomically(diskSession, in: dir)
                    let why = "ChatGPT 登录已失效（\(trouble.code)），请重新登录。"
                    self.lock.withLock {
                        self.saved = diskSession
                        self.hasLoadedDisk = true
                        if self.stoppedReason == nil { self.stoppedReason = why }
                    }
                    throw DiveError(why)
                }
                if let terminal = Self.terminalMessage(for: trouble.code) {
                    self.halt(terminal)
                    throw DiveError(terminal)
                }
                let codeSuffix = trouble.code.isEmpty ? "" : " \(trouble.code)"
                throw DiveError("ChatGPT 凭据续期失败（HTTP \(statusCode)\(codeSuffix)）。")
            }

            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw DiveError("登录服务返回的数据无法解析。")
            }
            try diskSession.applyTokenResponse(json)
            // Persist before updating memory: rotating refresh tokens are single-use.
            try Self.saveSessionAtomically(diskSession, in: dir)
            self.lock.withLock {
                self.saved = diskSession
                self.hasLoadedDisk = true
            }
        }
    }

    // MARK: - Interactive Browser OAuth Login & Logout

    func login(fresh: Bool = false) async throws -> Status {
        let dir = activeDirectory()
        var session = try await Self.withFileLock(in: dir) { () -> SavedSession in
            var existing = (try Self.loadSessionFromDisk(in: dir)) ?? SavedSession()
            if existing.host.isEmpty {
                existing.host = "urn:uuid:\(UUID().uuidString.lowercased())"
                try Self.saveSessionAtomically(existing, in: dir)
            }
            return existing
        }
        if fresh {
            session = SavedSession(host: session.host)
        }

        let attempt = try LoginAttempt.generate()
        let server = try LoopbackCallbackServer(
            expectedState: attempt.state,
            existingClientID: session.client
        )
        let redirectURI = "http://127.0.0.1:\(server.port)\(Self.callbackPath)"
        let authURL = try Self.buildAuthorizeURL(
            session: session,
            attempt: attempt,
            redirectURI: redirectURI
        )

        let loginID = UUID()
        let priorServer: LoopbackCallbackServer? = lock.withLock {
            let old = activeLoginServer
            activeLoginID = loginID
            activeLoginServer = server
            return old
        }
        priorServer?.cancel()

        defer {
            server.cancel()
            lock.withLock {
                if activeLoginID == loginID {
                    activeLoginID = nil
                    activeLoginServer = nil
                }
            }
        }

        server.start()

        let testOpener = lock.withLock { _browserOpenerForTesting }
        if let testOpener {
            testOpener(authURL)
        } else {
            let opened = await MainActor.run {
                NSWorkspace.shared.open(authURL)
            }
            if !opened {
                throw DiveError("无法打开系统浏览器完成 ChatGPT 登录。")
            }
        }

        let (code, returnedClientID) = try await withTaskCancellationHandler {
            try await server.waitForCallback(timeoutSeconds: Self.loginTimeoutSeconds)
        } onCancel: {
            server.cancel()
        }

        let updatedStatus: Status = try await Self.withFileLock(in: dir) {
            let diskSnapshot = try Self.loadSessionFromDisk(in: dir)
            if !fresh, let latest = diskSnapshot {
                let priorHost = session.host
                session = latest
                if session.host.isEmpty {
                    session.host = priorHost.isEmpty ? "urn:uuid:\(UUID().uuidString.lowercased())" : priorHost
                }
            }
            let effectiveClient = returnedClientID
            if session.client.isEmpty {
                session.client = effectiveClient
                // Persist newcomer client_id immediately so subsequent attempts never double-register,
                // without clobbering an already signed-in session during a fresh account switch.
                if diskSnapshot?.isSignedIn != true {
                    try Self.saveSessionAtomically(session, in: dir)
                }
            }

            let tokenEndpoint = try self.resolveAuthEndpoint(
                defaultURLString: Self.tokenURL,
                testOverride: self.overrideTokenEndpointForTesting
            )
            let tokenForm: [(String, String)] = [
                ("grant_type", "authorization_code"),
                ("client_id", effectiveClient),
                ("code", code),
                ("code_verifier", attempt.codeVerifier),
                ("redirect_uri", redirectURI),
                ("resource", Self.resource)
            ]
            let (tokenStatus, tokenData) = try await self.postForm(url: tokenEndpoint, form: tokenForm)
            guard (200..<300).contains(tokenStatus) else {
                let trouble = Self.parseTrouble(from: tokenData)
                let codeSuffix = trouble.code.isEmpty ? "" : " \(trouble.code)"
                throw DiveError("换取 ChatGPT 凭据失败（HTTP \(tokenStatus)\(codeSuffix)）。")
            }
            guard let tokenJSON = (try? JSONSerialization.jsonObject(with: tokenData)) as? [String: Any] else {
                throw DiveError("换取凭据返回格式无法解析。")
            }

            let jwksEndpoint = try self.resolveAuthEndpoint(
                defaultURLString: Self.jwksURL,
                testOverride: self.overrideJWKSEndpointForTesting
            )
            let (jwksStatus, jwksData) = try await self.getData(url: jwksEndpoint, bearer: nil)
            guard (200..<300).contains(jwksStatus) else {
                throw DiveError("无法获取登录服务公钥（HTTP \(jwksStatus)）。")
            }

            let idTokenString = tokenJSON["id_token"] as? String ?? ""
            let verified = try Self.verifyIDToken(
                idTokenString,
                jwksData: jwksData,
                clientID: effectiveClient,
                expectedNonce: attempt.nonce
            )

            if session.isSignedIn && !session.subject.isEmpty && session.subject != verified.subject {
                throw DiveError("登录的是另一个 ChatGPT 账号，原登录保持不变。如需更换账号请使用「切换账号」。")
            }

            var updated = session
            updated.client = effectiveClient
            updated.subject = verified.subject
            updated.email = verified.email
            updated.scopes = []

            try updated.applyTokenResponse(tokenJSON)

            if !updated.hasDirectScope {
                if diskSnapshot?.isSignedIn != true {
                    var cleared = updated
                    cleared.signOut()
                    try Self.saveSessionAtomically(cleared, in: dir)
                    self.lock.withLock {
                        self.saved = cleared
                        self.hasLoadedDisk = true
                    }
                }
                throw DiveError("登录时未授权使用 ChatGPT 订阅，请重新登录并在网页上同意。")
            }

            try Self.saveSessionAtomically(updated, in: dir)

            return self.lock.withLock {
                self.saved = updated
                self.hasLoadedDisk = true
                self.stoppedReason = nil
                self.plainTier = false
                self.plainReasoning = false
                return self.buildStatusLocked()
            }
        }

        return updatedStatus
    }

    func cancelLogin() {
        let server: LoopbackCallbackServer? = lock.withLock {
            let current = activeLoginServer
            activeLoginServer = nil
            activeLoginID = nil
            return current
        }
        server?.cancel()
    }

    func logout() async -> (localCleared: Bool, remoteRevoked: Bool) {
        cancelLogin()
        let dir = activeDirectory()
        do {
            return try await Self.withFileLock(in: dir) {
                guard var diskSession = try Self.loadSessionFromDisk(in: dir), diskSession.isSignedIn else {
                    self.lock.withLock {
                        self.saved.signOut()
                        self.hasLoadedDisk = true
                        self.stoppedReason = nil
                        self.plainTier = false
                        self.plainReasoning = false
                    }
                    return (localCleared: true, remoteRevoked: false)
                }

                var remoteRevoked = false
                if let revokeEndpoint = try? self.resolveAuthEndpoint(
                    defaultURLString: Self.revokeURL,
                    testOverride: self.overrideRevokeEndpointForTesting
                ) {
                    let form: [(String, String)] = [
                        ("token", diskSession.refresh),
                        ("token_type_hint", "refresh_token"),
                        ("client_id", diskSession.client)
                    ]
                    if let (status, _) = try? await self.postForm(url: revokeEndpoint, form: form),
                       (200..<300).contains(status) {
                        remoteRevoked = true
                    }
                }

                diskSession.signOut()
                try Self.saveSessionAtomically(diskSession, in: dir)
                self.lock.withLock {
                    self.saved = diskSession
                    self.hasLoadedDisk = true
                    self.stoppedReason = nil
                    self.plainTier = false
                    self.plainReasoning = false
                }
                return (localCleared: true, remoteRevoked: remoteRevoked)
            }
        } catch {
            lock.withLock {
                saved.signOut()
                stoppedReason = nil
                plainTier = false
                plainReasoning = false
            }
            return (localCleared: false, remoteRevoked: false)
        }
    }

    // MARK: - Model Discovery (`GET /v1/models`)

    func fetchModels() async throws -> [DiscoveredModel] {
        try await fetchModelEntries().map(\.discoveredModel)
    }

    func fetchModelEntries() async throws -> [SIWCModelEntry] {
        let endpoint = try resolveInferenceEndpoint(
            defaultURLString: Self.modelsURL,
            testOverride: overrideModelsEndpointForTesting
        )
        var renewed = false
        while true {
            let bearer = try await bearerHeaderValue()
            let (statusCode, data) = try await getData(url: endpoint, bearer: bearer)
            if !(200..<300).contains(statusCode) {
                let trouble = Self.parseTrouble(from: data)
                if let terminal = Self.terminalMessage(for: trouble.code) {
                    halt(terminal)
                    throw DiveError(terminal)
                }
                if statusCode == 401 && !renewed {
                    renewed = true
                    let rawToken = bearer.hasPrefix("Bearer ")
                        ? String(bearer.dropFirst("Bearer ".count))
                        : bearer
                    try await coordinator.renew(badToken: rawToken, enoughSeconds: Self.lastSeconds, manager: self)
                    continue
                }
                let safeDetail = redact(trouble.text)
                let codePart = trouble.code.isEmpty ? "" : " \(trouble.code)"
                let detailPart = safeDetail.isEmpty ? "" : "：\(safeDetail)"
                throw DiveError("无法获取 ChatGPT 模型列表（HTTP \(statusCode)\(codePart)）\(detailPart)")
            }
            return try Self.parseSIWCModelEntries(from: data)
        }
    }

    static func parseSIWCModelEntries(from data: Data) throws -> [SIWCModelEntry] {
        guard data.count <= maxHTTPBodyBytes else {
            throw DiveError("模型列表响应过大。")
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw DiveError("模型列表格式未知。")
        }
        let rawList: [Any]
        if let models = root["models"] as? [Any] {
            rawList = models
        } else if let dataList = root["data"] as? [Any] {
            rawList = dataList
        } else {
            throw DiveError("模型列表格式未知。")
        }

        var seen = Set<String>()
        var result: [SIWCModelEntry] = []
        for entry in rawList {
            guard let item = entry as? [String: Any] else { continue }
            if let visRaw = item["visibility"], !(visRaw is NSNull) {
                guard let vis = visRaw as? String, vis == "list" else { continue }
            }
            let rawSlug = (item["slug"] as? String) ?? (item["id"] as? String) ?? ""
            let slug = rawSlug.trimmed
            let hasControl = slug.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            guard !slug.isEmpty, slug.count <= 180, !hasControl, seen.insert(slug).inserted else {
                continue
            }
            let displayName = (item["display_name"] as? String)?.trimmed ?? ""
            result.append(SIWCModelEntry(slug: slug, displayName: displayName))
        }
        return result
    }

    // MARK: - SIWC Error Classification & Request Fitting

    static func parseTrouble(from data: Data) -> SIWCTrouble {
        guard !data.isEmpty,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return SIWCTrouble(code: "", param: "", text: "")
        }
        return parseTrouble(from: json)
    }

    static func parseTrouble(from json: [String: Any]) -> SIWCTrouble {
        let container = (json["error"] as? [String: Any]) ?? json
        func firstString(_ keys: [String]) -> String {
            for key in keys {
                if let str = container[key] as? String, !str.isEmpty {
                    return str
                }
            }
            return ""
        }
        return SIWCTrouble(
            code: firstString(["code", "error", "type"]),
            param: firstString(["param"]),
            text: firstString(["message", "error_description", "detail"])
        )
    }

    static func terminalMessage(for code: String) -> String? {
        switch code {
        case "subscription_sharing_usage_limit_exceeded":
            return "ChatGPT 订阅额度已用完，或达到为本程序设置的上限：\(usageURL)"
        case "subscription_sharing_user_not_eligible":
            return "该 ChatGPT 账号或工作区不支持在第三方程序中使用订阅。"
        case "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context":
            return "登录时未授权使用 ChatGPT 订阅，请重新登录并在网页上同意。"
        default:
            return nil
        }
    }

    static func isSignedOutCode(_ code: String) -> Bool {
        switch code {
        case "invalid_grant",
             "invalid_refresh_token",
             "token_expired",
             "refresh_token_expired",
             "refresh_token_invalidated",
             "refresh_token_reused":
            return true
        default:
            return false
        }
    }

    func fitResponsesBody(
        _ body: inout [String: Any],
        enableParallelToolCalls: Bool,
        isStructuredJSON: Bool,
        usePriorityTier: Bool = false
    ) throws {
        let (stopped, usePlainTier, usePlainReasoning) = lock.withLock {
            (stoppedReason, plainTier, plainReasoning)
        }
        if let why = stopped {
            throw DiveError(why)
        }

        let existingTools = body["tools"] as? [[String: Any]]
        let toolChoiceIsNone = (body["tool_choice"] as? String)?.lowercased() == "none"
        let useRespondJSON = isStructuredJSON
            || existingTools == nil
            || existingTools!.isEmpty
            || toolChoiceIsNone

        let existingTier = (body["service_tier"] as? String)?.lowercased()
        let wantsPriority = usePriorityTier || existingTier == "fast" || existingTier == "priority"
        body.removeValue(forKey: "service_tier")

        for key in Self.forbiddenResponsesKeys {
            body.removeValue(forKey: key)
        }

        body["store"] = false
        body["stream"] = true
        body["parallel_tool_calls"] = enableParallelToolCalls

        if let inputText = body["input"] as? String {
            body["input"] = [["role": "user", "content": inputText]]
        } else if let inputObject = body["input"] as? [String: Any] {
            body["input"] = [inputObject]
        } else if body["input"] == nil {
            body["input"] = [] as [[String: Any]]
        }

        if useRespondJSON {
            body["tools"] = [[
                "type": "namespace",
                "name": "pc",
                "description": "Everything you can do on the user's PC.",
                "tools": [Self.respondJSONTool]
            ] as [String: Any]]
        } else if let existingTools {
            let alreadyWrapped = existingTools.count == 1
                && (existingTools[0]["type"] as? String) == "namespace"
                && (existingTools[0]["name"] as? String) == "pc"
                && existingTools[0]["tools"] != nil
            if !alreadyWrapped {
                body["tools"] = [[
                    "type": "namespace",
                    "name": "pc",
                    "description": "Everything you can do on the user's PC.",
                    "tools": existingTools
                ] as [String: Any]]
            }
        }
        body["tool_choice"] = "required"

        if wantsPriority && !usePlainTier {
            body["service_tier"] = "priority"
        }

        if usePlainReasoning {
            body.removeValue(forKey: "reasoning")
            body.removeValue(forKey: "reasoning_effort")
        }
    }

    func handleHTTPRefusal(
        statusCode: Int,
        responseData: Data,
        requestBody: inout [String: Any],
        usedBearer: String,
        renewed: inout Bool
    ) async throws -> RefusalResolution {
        let trouble = Self.parseTrouble(from: responseData)
        if let terminal = Self.terminalMessage(for: trouble.code) {
            halt(terminal)
            throw DiveError(terminal)
        }

        if statusCode == 400 {
            if trouble.param.localizedCaseInsensitiveContains("service_tier") {
                lock.withLock { plainTier = true }
                return requestBody.removeValue(forKey: "service_tier") != nil ? .retry : .notHandled
            }
            if trouble.param.localizedCaseInsensitiveContains("reasoning") {
                lock.withLock { plainReasoning = true }
                let removedReasoning = requestBody.removeValue(forKey: "reasoning") != nil
                let removedEffort = requestBody.removeValue(forKey: "reasoning_effort") != nil
                return (removedReasoning || removedEffort) ? .retry : .notHandled
            }
        }

        if statusCode == 401 {
            if renewed {
                let codeLabel = trouble.code.isEmpty ? "401" : trouble.code
                let why = "ChatGPT 登录被拒绝（\(codeLabel)），请重新登录。"
                halt(why)
                throw DiveError(why)
            }
            renewed = true
            let rawToken: String
            if usedBearer.hasPrefix("Bearer ") {
                rawToken = String(usedBearer.dropFirst("Bearer ".count))
            } else {
                rawToken = usedBearer
            }
            try await coordinator.renew(badToken: rawToken, enoughSeconds: Self.lastSeconds, manager: self)
            return .retry
        }

        return .notHandled
    }

    func recordStreamError(code: String, param: String, message: String, statusCode: Int?) throws {
        if param.localizedCaseInsensitiveContains("service_tier") {
            lock.withLock { plainTier = true }
        }
        if param.localizedCaseInsensitiveContains("reasoning") {
            lock.withLock { plainReasoning = true }
        }
        if let terminal = Self.terminalMessage(for: code) {
            halt(terminal)
            throw DiveError(terminal)
        }
        if Self.isSignedOutCode(code) {
            let why = "ChatGPT 登录已失效（\(code)），请重新登录。"
            halt(why)
            throw DiveError(why)
        }
        _ = (message, statusCode)
    }

    // MARK: - Static Protocol Helpers (Exposed for Unit Tests)

    static func buildAuthorizeURL(
        session: SavedSession,
        attempt: LoginAttempt,
        redirectURI: String
    ) throws -> URL {
        let challengeDigest = SHA256.hash(data: Data(attempt.codeVerifier.utf8))
        let challenge = base64URLEncode(Data(challengeDigest))
        let isNew = session.client.isEmpty

        var params: [(String, String)] = [
            ("client_id", isNew ? newcomerClientID : session.client),
            ("response_type", "code"),
            ("redirect_uri", redirectURI),
            ("scope", scopes),
            ("resource", resource),
            ("state", attempt.state),
            ("nonce", attempt.nonce),
            ("code_challenge_method", "S256"),
            ("code_challenge", challenge),
            ("ext_agent_host_id", session.host)
        ]
        if isNew {
            params.append(("agent_name_hint", appNameHint))
        } else if !session.hasDirectScope {
            params.append(("prompt", "consent"))
        }

        let query = formEncode(params)
        guard let url = URL(string: "\(authorizeURL)?\(query)"), isAllowedAuthURL(url) else {
            throw DiveError("无法构建 ChatGPT 登录链接。")
        }
        return url
    }

    static func parseCallbackHTTPRequest(
        _ rawHead: String,
        port: UInt16,
        expectedState: String,
        existingClientID: String
    ) -> CallbackParseResult {
        let expectedHost = "127.0.0.1:\(port)"
        let headOnly: String
        if let endRange = rawHead.range(of: "\r\n\r\n") {
            headOnly = String(rawHead[..<endRange.lowerBound])
        } else if let endRange = rawHead.range(of: "\n\n") {
            headOnly = String(rawHead[..<endRange.lowerBound])
        } else {
            headOnly = rawHead
        }

        // Split on Unicode scalar LF so Swift's `\r\n` grapheme cluster doesn't skip line breaks.
        let lines: [String] = headOnly.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { slice in
            if slice.last == "\r" {
                return String(String.UnicodeScalarView(slice.dropLast()))
            }
            return String(String.UnicodeScalarView(slice))
        }
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .ignored("此地址只接收登录结果")
        }
        let reqParts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard reqParts.count == 3 else {
            return .ignored("无效的请求")
        }
        let method = String(reqParts[0])
        let target = String(reqParts[1])
        let version = String(reqParts[2])
        guard version.hasPrefix("HTTP/1.") else {
            return .ignored("无效的请求")
        }

        var hostValues: [String] = []
        for headerLine in lines.dropFirst() {
            if headerLine.isEmpty { break }
            guard let colon = headerLine.firstIndex(of: ":") else { continue }
            let name = headerLine[..<colon].trimmingCharacters(in: .whitespaces)
            if name.lowercased() == "host" {
                let value = headerLine[headerLine.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                hostValues.append(value)
            }
        }
        let hostMatches = hostValues.count == 1 && hostValues[0] == expectedHost

        guard method == "GET",
              hostMatches,
              target.hasPrefix("/"),
              !target.hasPrefix("//"),
              !target.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              let comps = URLComponents(string: "http://\(expectedHost)\(target)"),
              comps.host == "127.0.0.1",
              comps.port == Int(port),
              comps.path == callbackPath else {
            return .ignored("此地址只接收登录结果")
        }

        let queryItems = comps.queryItems ?? []
        func allValues(_ key: String) -> [String] {
            queryItems.filter { $0.name == key }.map { $0.value ?? "" }
        }

        let stateValues = allValues("state")
        guard stateValues.count == 1,
              constantTimeEquals(stateValues[0], expectedState) else {
            return .ignored("不是本次登录的结果")
        }

        let issValues = allValues("iss")
        if !issValues.isEmpty {
            guard issValues.count == 1, issValues[0] == issuer else {
                return .failed("登录结果的来源不符")
            }
        }

        let errorValues = allValues("error")
        if let lastError = errorValues.last, !lastError.isEmpty {
            let clean = String(lastError.unicodeScalars.filter {
                ($0.value >= 48 && $0.value <= 57)
                    || ($0.value >= 65 && $0.value <= 90)
                    || ($0.value >= 97 && $0.value <= 122)
                    || $0 == "_"
            }.prefix(60))
            if clean == "access_denied" {
                return .failed("授权被拒绝")
            }
            return .failed("登录失败：\(clean)")
        }

        let codeValues = allValues("code")
        let clientValues = allValues("client_id")
        guard codeValues.count == 1, clientValues.count <= 1 else {
            return .failed("登录结果不完整")
        }
        let code = codeValues[0]
        let givenClient = clientValues.first ?? ""
        let resolvedClient = givenClient.isEmpty ? existingClientID : givenClient

        let validClientChars = !resolvedClient.isEmpty
            && resolvedClient.utf8.count <= 200
            && resolvedClient.unicodeScalars.allSatisfy {
                ($0.value >= 48 && $0.value <= 57)
                    || ($0.value >= 65 && $0.value <= 90)
                    || ($0.value >= 97 && $0.value <= 122)
                    || $0 == "_"
                    || $0 == "-"
            }

        guard !code.isEmpty,
              !code.contains(where: { $0.isWhitespace || $0.isNewline }),
              validClientChars,
              resolvedClient != newcomerClientID,
              (existingClientID.isEmpty || existingClientID == resolvedClient) else {
            return .failed("登录结果不完整")
        }

        return .code(code: code, clientID: resolvedClient)
    }

    static func verifyIDToken(
        _ token: String,
        jwksData: Data,
        clientID: String,
        expectedNonce: String,
        now: Int64 = unixNow()
    ) throws -> VerifiedIDToken {
        guard let jwks = (try? JSONSerialization.jsonObject(with: jwksData)) as? [String: Any] else {
            throw DiveError("登录服务公钥格式未知。")
        }
        return try verifyIDToken(token, jwks: jwks, clientID: clientID, expectedNonce: expectedNonce, now: now)
    }

    static func verifyIDToken(
        _ token: String,
        jwks: [String: Any],
        clientID: String,
        expectedNonce: String,
        now: Int64 = unixNow()
    ) throws -> VerifiedIDToken {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            throw DiveError("登录令牌格式错误。")
        }
        let headStr = String(parts[0])
        let bodyStr = String(parts[1])
        let sigStr = String(parts[2])
        guard !headStr.isEmpty, !bodyStr.isEmpty, !sigStr.isEmpty else {
            throw DiveError("登录令牌格式错误。")
        }

        guard let headData = base64URLDecode(headStr),
              let bodyData = base64URLDecode(bodyStr),
              let sigData = base64URLDecode(sigStr),
              let header = (try? JSONSerialization.jsonObject(with: headData)) as? [String: Any],
              let claims = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] else {
            throw DiveError("登录令牌解码失败。")
        }

        guard (header["alg"] as? String) == "RS256" else {
            throw DiveError("登录令牌签名算法不符。")
        }
        guard let headerKid = header["kid"] as? String, !headerKid.isEmpty else {
            throw DiveError("登录令牌缺少公钥标识。")
        }

        guard let keys = jwks["keys"] as? [[String: Any]],
              let matchingKey = keys.first(where: { key in
                  guard (key["kid"] as? String) == headerKid,
                        (key["kty"] as? String) == "RSA" else {
                      return false
                  }
                  if let keyAlg = key["alg"] as? String, !keyAlg.isEmpty, keyAlg != "RS256" {
                      return false
                  }
                  if let keyUse = key["use"] as? String, !keyUse.isEmpty, keyUse != "sig" {
                      return false
                  }
                  return true
              }) else {
            throw DiveError("没有对应的登录验证公钥。")
        }

        guard let nRawStr = matchingKey["n"] as? String,
              let eRawStr = matchingKey["e"] as? String,
              let nRaw = base64URLDecode(nRawStr),
              let eRaw = base64URLDecode(eRawStr) else {
            throw DiveError("登录公钥参数损坏。")
        }

        let nStripped = Data(nRaw.drop(while: { $0 == 0 }))
        let eStripped = Data(eRaw.drop(while: { $0 == 0 }))
        guard nStripped.count >= 256,
              eStripped.count >= 1,
              eStripped.count <= 8,
              let lastE = eStripped.last,
              (lastE & 1) == 1,
              !(eStripped.count == 1 && lastE == 1) else {
            throw DiveError("登录公钥不符合安全要求。")
        }

        let pkcs1DER = buildRSAPublicKeyPKCS1DER(modulus: nStripped, exponent: eStripped)
        let keyAttrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: nStripped.count * 8
        ]
        var createError: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(pkcs1DER as CFData, keyAttrs as CFDictionary, &createError) else {
            throw DiveError("无法载入登录验证公钥。")
        }

        let signingInput = Data("\(headStr).\(bodyStr)".utf8)
        var verifyError: Unmanaged<CFError>?
        let verified = SecKeyVerifySignature(
            secKey,
            .rsaSignatureMessagePKCS1v15SHA256,
            signingInput as CFData,
            sigData as CFData,
            &verifyError
        )
        guard verified else {
            throw DiveError("登录结果签名无效。")
        }

        guard let iss = claims["iss"] as? String, iss == issuer else {
            throw DiveError("登录令牌签发者不符。")
        }
        guard !clientID.isEmpty else {
            throw DiveError("客户端标识为空。")
        }

        let azpRaw = claims["azp"]
        let azpString: String?
        if azpRaw == nil || (azpRaw is NSNull) {
            azpString = nil
        } else if let s = azpRaw as? String {
            azpString = s
        } else {
            throw DiveError("登录令牌受众不符。")
        }

        if let azpString, azpString != clientID {
            throw DiveError("登录令牌受众不符。")
        }

        let audienceMatches: Bool
        if let audStr = claims["aud"] as? String {
            audienceMatches = (audStr == clientID)
        } else if let audArr = claims["aud"] as? [String] {
            audienceMatches = audArr.contains(clientID) && (audArr.count == 1 || azpString == clientID)
        } else {
            audienceMatches = false
        }
        guard audienceMatches else {
            throw DiveError("登录令牌受众不符。")
        }

        guard let nonce = claims["nonce"] as? String,
              !expectedNonce.isEmpty,
              constantTimeEquals(nonce, expectedNonce) else {
            throw DiveError("不是本次登录的结果。")
        }
        let minExpResult = now.subtractingReportingOverflow(5)
        let minExp = minExpResult.overflow ? Int64.min : minExpResult.partialValue
        let maxIatResult = now.addingReportingOverflow(300)
        let maxIat = maxIatResult.overflow ? Int64.max : maxIatResult.partialValue
        guard let exp = jsonInt64(claims["exp"]),
              let iat = jsonInt64(claims["iat"]),
              exp >= minExp,
              iat <= maxIat else {
            throw DiveError("登录结果已过期或时间无效。")
        }
        guard let subject = claims["sub"] as? String, !subject.isEmpty else {
            throw DiveError("登录结果缺少账号标识。")
        }

        let email = (claims["email"] as? String) ?? ""
        return VerifiedIDToken(
            subject: subject,
            email: email,
            issuer: iss,
            expiresAt: exp,
            issuedAt: iat
        )
    }

    /// Strict RFC 3986 form encoding (`A-Za-z0-9-._~` unescaped; all other UTF-8 bytes as uppercase `%XX`).
    static func formEncode(_ pairs: [(String, String)]) -> String {
        pairs.map { "\(rfc3986Encode($0.0))=\(rfc3986Encode($0.1))" }.joined(separator: "&")
    }

    static func parseEarliestRefreshAt(_ raw: Any?) -> Int64? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let ts = jsonInt64(raw) {
            return ts
        }
        if let str = raw as? String {
            let trimmed = str.trimmed
            guard !trimmed.isEmpty else { return nil }
            let withFrac = ISO8601DateFormatter()
            withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = withFrac.date(from: trimmed) {
                return Int64(date.timeIntervalSince1970)
            }
            let withoutFrac = ISO8601DateFormatter()
            withoutFrac.formatOptions = [.withInternetDateTime]
            if let date = withoutFrac.date(from: trimmed) {
                return Int64(date.timeIntervalSince1970)
            }
        }
        return nil
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Strict unpadded base64url decoder rejecting invalid lengths (`len % 4 == 1`), whitespace, padding, and bad chars.
    static func base64URLDecode(_ input: String) -> Data? {
        let utf8 = input.utf8
        let len = utf8.count
        let rem = len % 4
        guard rem != 1 else { return nil }
        var standard = String()
        standard.reserveCapacity(len + (rem == 0 ? 0 : (4 - rem)))
        for byte in utf8 {
            switch byte {
            case 0x41...0x5A, // A-Z
                 0x61...0x7A, // a-z
                 0x30...0x39: // 0-9
                standard.append(Character(UnicodeScalar(byte)))
            case 0x2D: // -
                standard.append("+")
            case 0x5F: // _
                standard.append("/")
            default:
                return nil
            }
        }
        if rem == 2 {
            standard.append("==")
        } else if rem == 3 {
            standard.append("=")
        }
        return Data(base64Encoded: standard)
    }

    static func randomBase64URL(byteCount: Int) throws -> String {
        guard byteCount > 0 else {
            throw DiveError("随机数长度无效。")
        }
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw DiveError("无法生成安全随机数（OSStatus \(status)）。")
        }
        return base64URLEncode(Data(bytes))
    }

    static func unixNow() -> Int64 {
        Int64(Date().timeIntervalSince1970)
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8)
        let rhs = Array(b.utf8)
        let count = max(lhs.count, rhs.count)
        var diff: UInt8 = (lhs.count == rhs.count) ? 0 : 1
        for i in 0..<count {
            let x: UInt8 = i < lhs.count ? lhs[i] : 0
            let y: UInt8 = i < rhs.count ? rhs[i] : 0
            diff |= (x ^ y)
        }
        return diff == 0 && !lhs.isEmpty
    }

    private static func rfc3986Encode(_ value: String) -> String {
        var out = String()
        out.reserveCapacity(value.utf8.count)
        let hex: [UInt8] = Array("0123456789ABCDEF".utf8)
        for byte in value.utf8 {
            let isUnreserved = (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A)             // a-z
                || (byte >= 0x30 && byte <= 0x39)             // 0-9
                || byte == 0x2D                               // -
                || byte == 0x2E                               // .
                || byte == 0x5F                               // _
                || byte == 0x7E                               // ~
            if isUnreserved {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append("%")
                out.append(Character(UnicodeScalar(hex[Int(byte >> 4)])))
                out.append(Character(UnicodeScalar(hex[Int(byte & 0x0F)])))
            }
        }
        return out
    }

    private static func jsonInt64(_ raw: Any?) -> Int64? {
        guard let num = raw as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let d = num.doubleValue
        guard d.isFinite, d >= Double(Int64.min), d <= Double(Int64.max), floor(d) == d else {
            return nil
        }
        return num.int64Value
    }

    // MARK: - ASN.1 DER PKCS#1 RSAPublicKey Builder

    private static func derLength(_ length: Int) -> Data {
        if length < 0x80 {
            return Data([UInt8(length)])
        } else if length <= 0xFF {
            return Data([0x81, UInt8(length)])
        } else if length <= 0xFFFF {
            return Data([0x82, UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
        } else {
            return Data([0x83, UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
        }
    }

    private static func derInteger(_ strippedUnsignedBigEndian: Data) -> Data {
        var body = Data()
        body.reserveCapacity(strippedUnsignedBigEndian.count + 1)
        if let first = strippedUnsignedBigEndian.first, (first & 0x80) != 0 {
            body.append(0x00)
        }
        body.append(strippedUnsignedBigEndian)
        var out = Data([0x02])
        out.append(derLength(body.count))
        out.append(body)
        return out
    }

    private static func buildRSAPublicKeyPKCS1DER(modulus: Data, exponent: Data) -> Data {
        let nTLV = derInteger(modulus)
        let eTLV = derInteger(exponent)
        var seqBody = Data()
        seqBody.reserveCapacity(nTLV.count + eTLV.count)
        seqBody.append(nTLV)
        seqBody.append(eTLV)
        var out = Data([0x30])
        out.append(derLength(seqBody.count))
        out.append(seqBody)
        return out
    }

    // MARK: - Isolated 0600 Storage & Non-Blocking Cross-Process flock

    private static func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func ensureSecureDirectory(_ dir: URL) throws {
        guard !isSymlink(dir) else {
            throw DiveError("拒绝访问符号链接配置目录。")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard !isSymlink(dir) else {
            throw DiveError("拒绝访问符号链接配置目录。")
        }
        _ = Darwin.chmod(dir.path, 0o700)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }

    private static func loadSessionFromDisk(in dir: URL) throws -> SavedSession? {
        guard !isSymlink(dir) else {
            throw DiveError("拒绝读取符号链接配置目录。")
        }
        let url = dir.appendingPathComponent(sessionFileName)
        guard !isSymlink(url) else {
            throw DiveError("拒绝读取符号链接登录凭据文件。")
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            let err = errno
            if err == ENOENT { return nil }
            if err == ELOOP { throw DiveError("拒绝读取符号链接登录凭据文件。") }
            throw DiveError("无法读取 ChatGPT 登录凭据文件（errno \(err)）。")
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw DiveError("无法检查登录凭据文件状态。")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw DiveError("登录凭据路径不是普通文件。")
        }
        guard st.st_size >= 0 && st.st_size <= Int64(maxSessionFileBytes) else {
            throw DiveError("登录凭据文件大小异常。")
        }
        if (st.st_mode & 0o777) != 0o600 {
            _ = Darwin.fchmod(fd, 0o600)
        }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                data.append(buffer, count: n)
                if data.count > maxSessionFileBytes {
                    throw DiveError("登录凭据文件过大。")
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw DiveError("读取登录凭据文件失败（errno \(errno)）。")
            }
        }
        guard !data.isEmpty else { return nil }
        do {
            return try JSONDecoder().decode(SavedSession.self, from: data)
        } catch {
            throw DiveError("ChatGPT 登录凭据文件已损坏。")
        }
    }

    private static func saveSessionAtomically(_ session: SavedSession, in dir: URL) throws {
        try ensureSecureDirectory(dir)
        let url = dir.appendingPathComponent(sessionFileName)
        guard !isSymlink(url) else {
            throw DiveError("拒绝写入符号链接登录凭据文件。")
        }

        let data = try JSONEncoder().encode(session)
        let tmpURL = dir.appendingPathComponent(".chatgpt_siwc.\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw DiveError("无法创建临时登录凭据文件（errno \(errno)）。")
        }

        var closed = false
        func cleanupTemp() {
            if !closed {
                _ = Darwin.close(fd)
                closed = true
            }
            _ = Darwin.unlink(tmpURL.path)
        }

        _ = Darwin.fchmod(fd, 0o600)

        let writeOK = data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var offset = 0
            while offset < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard writeOK else {
            cleanupTemp()
            throw DiveError("写入临时登录凭据文件失败。")
        }
        _ = Darwin.fsync(fd)
        let closeRC = Darwin.close(fd)
        closed = true
        guard closeRC == 0 else {
            _ = Darwin.unlink(tmpURL.path)
            throw DiveError("关闭临时登录凭据文件失败。")
        }

        let fm = FileManager.default
        do {
            _ = try fm.replaceItemAt(url, withItemAt: tmpURL, backupItemName: nil, options: [.usingNewMetadataOnly])
            _ = Darwin.chmod(url.path, 0o600)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let attrs = try fm.attributesOfItem(atPath: url.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            guard (perms & 0o777) == 0o600 else {
                throw DiveError("登录凭据文件权限校验失败。")
            }
        } catch {
            _ = Darwin.unlink(tmpURL.path)
            throw error
        }
    }

    /// Acquires a cross-process non-blocking `flock` without blocking Swift cooperative threads and never unlinks `.lock`.
    private static func withFileLock<T>(in dir: URL, _ body: () async throws -> T) async throws -> T {
        try ensureSecureDirectory(dir)
        let lockURL = dir.appendingPathComponent(lockFileName)
        guard !isSymlink(lockURL) else {
            throw DiveError("拒绝使用符号链接锁文件。")
        }
        let fd = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP { throw DiveError("拒绝使用符号链接锁文件。") }
            throw DiveError("无法打开登录凭据锁文件（errno \(err)）。")
        }
        _ = Darwin.fchmod(fd, 0o600)

        var locked = false
        defer {
            if locked {
                _ = bsdFlock(fd, LOCK_UN)
            }
            _ = Darwin.close(fd)
        }

        for attempt in 0..<lockPollAttempts {
            try Task.checkCancellation()
            if bsdFlock(fd, LOCK_EX | LOCK_NB) == 0 {
                locked = true
                break
            }
            let err = errno
            if err == EINTR {
                continue
            }
            if err == EWOULDBLOCK || err == EAGAIN {
                if attempt + 1 >= lockPollAttempts {
                    throw DiveError("登录信息正被另一个进程占用，请稍后重试。")
                }
                try await Task.sleep(for: .milliseconds(lockPollIntervalMs))
                continue
            }
            throw DiveError("无法锁定登录凭据文件（errno \(err)）。")
        }

        guard locked else {
            throw DiveError("登录信息正被另一个进程占用，请稍后重试。")
        }
        return try await body()
    }

    // MARK: - Dedicated Ephemeral HTTP Helpers

    private func postForm(url: URL, form: [(String, String)]) async throws -> (Int, Data) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Data(Self.formEncode(form).utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await httpSession.data(for: req)
        } catch {
            // Never leak request body (contains refresh_token / code / code_verifier).
            throw DiveError("无法连接 ChatGPT 登录服务。")
        }
        guard data.count <= Self.maxHTTPBodyBytes else {
            throw DiveError("登录服务响应过大。")
        }
        guard let http = response as? HTTPURLResponse else {
            throw DiveError("登录服务无有效响应。")
        }
        return (http.statusCode, data)
    }

    private func getData(url: URL, bearer: String?) async throws -> (Int, Data) {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer {
            req.setValue(bearer, forHTTPHeaderField: "Authorization")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await httpSession.data(for: req)
        } catch {
            throw DiveError("无法连接 ChatGPT 服务。")
        }
        guard data.count <= Self.maxHTTPBodyBytes else {
            throw DiveError("服务响应过大。")
        }
        guard let http = response as? HTTPURLResponse else {
            throw DiveError("服务无有效响应。")
        }
        return (http.statusCode, data)
    }
}

// MARK: - Single-Flight Actor Renewal Coordinator

private actor RenewalCoordinator {
    private var activeTask: Task<Void, Error>?
    private var lastQuietAttempt: ContinuousClock.Instant?

    func renew(badToken: String, enoughSeconds: Int64, manager: ChatGPTSubscriptionManager) async throws {
        while let existing = activeTask {
            try await existing.value
            if manager.hasSufficientToken(excluding: badToken, minRemaining: enoughSeconds) {
                return
            }
        }
        if manager.hasSufficientToken(excluding: badToken, minRemaining: enoughSeconds) {
            return
        }
        let task = Task<Void, Error> {
            try await manager.performLockedRefresh(badToken: badToken, enoughSeconds: enoughSeconds)
        }
        activeTask = task
        defer {
            if activeTask == task { activeTask = nil }
            lastQuietAttempt = .now
        }
        try await task.value
    }

    func renewQuietly(manager: ChatGPTSubscriptionManager) async {
        guard activeTask == nil else { return }
        if let last = lastQuietAttempt, last.duration(to: .now) < .seconds(30) {
            return
        }
        lastQuietAttempt = .now
        let task = Task<Void, Error> {
            try await manager.performLockedRefresh(badToken: "", enoughSeconds: ChatGPTSubscriptionManager.soonSeconds)
        }
        activeTask = task
        defer {
            if activeTask == task { activeTask = nil }
            lastQuietAttempt = .now
        }
        _ = try? await task.value
    }
}

// MARK: - Strict BSD AF_INET Loopback Callback Server (127.0.0.1:0)

private final class LoopbackCallbackServer: @unchecked Sendable {
    private static let maxConcurrentConnections = 32
    private static let maxHeadBytes = 16_384
    private static let clientReadTimeoutSeconds: TimeInterval = 10
    private static let clientWriteTimeoutSeconds: TimeInterval = 5

    let port: UInt16

    private let expectedState: String
    private let existingClientID: String

    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "com.aircue.siwc.callback.accept")
    private let workerQueue = DispatchQueue(label: "com.aircue.siwc.callback.worker", attributes: .concurrent)
    private let workerGroup = DispatchGroup()

    private var listenFD: Int32
    private var wakeReadFD: Int32
    private var wakeWriteFD: Int32

    private var started = false
    private var stopped = false
    private var activeWorkers = 0

    private var continuation: CheckedContinuation<(code: String, clientID: String), Error>?
    private var pendingResult: Result<(code: String, clientID: String), Error>?
    private var timeoutTimer: DispatchSourceTimer?

    init(expectedState: String, existingClientID: String) throws {
        self.expectedState = expectedState
        self.existingClientID = existingClientID

        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            throw DiveError("无法初始化本地登录回调通道。")
        }
        Self.setNonBlocking(pipeFDs[0])
        Self.setNonBlocking(pipeFDs[1])
        self.wakeReadFD = pipeFDs[0]
        self.wakeWriteFD = pipeFDs[1]

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            _ = Darwin.close(pipeFDs[0])
            _ = Darwin.close(pipeFDs[1])
            throw DiveError("无法创建本地登录回调监听套接字。")
        }

        // Explicitly NO SO_REUSEADDR to prevent local port hijacking.
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        Self.setNonBlocking(fd)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.close(pipeFDs[0])
            _ = Darwin.close(pipeFDs[1])
            throw DiveError("无法绑定本地回环登录回调端口（errno \(errno)）。")
        }

        guard Darwin.listen(fd, 16) == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.close(pipeFDs[0])
            _ = Darwin.close(pipeFDs[1])
            throw DiveError("无法监听本地回环登录回调端口（errno \(errno)）。")
        }

        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(fd, saPtr, &boundLen)
            }
        }
        guard nameRC == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.close(pipeFDs[0])
            _ = Darwin.close(pipeFDs[1])
            throw DiveError("无法获取本地登录回调端口。")
        }
        let assignedPort = UInt16(bigEndian: bound.sin_port)
        guard assignedPort != 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.close(pipeFDs[0])
            _ = Darwin.close(pipeFDs[1])
            throw DiveError("本地登录回调端口无效。")
        }

        self.listenFD = fd
        self.port = assignedPort
    }

    deinit {
        if !started {
            if listenFD >= 0 { _ = Darwin.close(listenFD) }
            if wakeReadFD >= 0 { _ = Darwin.close(wakeReadFD) }
            if wakeWriteFD >= 0 { _ = Darwin.close(wakeWriteFD) }
        }
    }

    func start() {
        let shouldStart: Bool = lock.withLock {
            if started || stopped { return false }
            started = true
            return true
        }
        guard shouldStart else { return }

        acceptQueue.async { [self] in
            self.runAcceptLoop()
        }
    }

    func waitForCallback(timeoutSeconds: Int) async throws -> (code: String, clientID: String) {
        return try await withCheckedThrowingContinuation { cont in
            let immediate: Result<(code: String, clientID: String), Error>? = lock.withLock {
                if let res = pendingResult {
                    return res
                }
                continuation = cont
                let timer = DispatchSource.makeTimerSource(queue: acceptQueue)
                timer.schedule(deadline: .now() + .seconds(timeoutSeconds))
                timer.setEventHandler { [weak self] in
                    self?.finish(.failure(DiveError("等待浏览器完成 ChatGPT 登录超时。")))
                }
                timeoutTimer = timer
                timer.resume()
                return nil
            }
            if let immediate {
                cont.resume(with: immediate)
            }
        }
    }

    func cancel() {
        finish(.failure(DiveError("已取消 ChatGPT 登录。")))
    }

    private func finish(_ result: Result<(code: String, clientID: String), Error>) {
        let (cont, timer): (CheckedContinuation<(code: String, clientID: String), Error>?, DispatchSourceTimer?) = lock.withLock {
            if stopped { return (nil, nil) }
            stopped = true
            pendingResult = result
            let c = continuation
            continuation = nil
            let t = timeoutTimer
            timeoutTimer = nil
            // Wake poll() in both accept loop and active workers.
            var byte: UInt8 = 1
            if wakeWriteFD >= 0 {
                _ = Darwin.write(wakeWriteFD, &byte, 1)
            }
            return (c, t)
        }
        timer?.cancel()
        cont?.resume(with: result)
    }

    private func runAcceptLoop() {
        let lfd = listenFD
        let wfd = wakeReadFD

        while true {
            if lock.withLock({ stopped }) { break }

            var pfds = [
                pollfd(fd: lfd, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wfd, events: Int16(POLLIN), revents: 0)
            ]
            let rc = Darwin.poll(&pfds, 2, -1)
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                break
            }
            if (pfds[0].revents & Int16(POLLERR | POLLNVAL)) != 0 {
                break
            }
            if (pfds[0].revents & Int16(POLLIN)) != 0 {
                while true {
                    let clientFD = Darwin.accept(lfd, nil, nil)
                    if clientFD < 0 {
                        let err = errno
                        if err == EINTR { continue }
                        break
                    }
                    var one: Int32 = 1
                    _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                    Self.setNonBlocking(clientFD)

                    let admitted: Bool = lock.withLock {
                        if stopped || activeWorkers >= Self.maxConcurrentConnections {
                            return false
                        }
                        activeWorkers += 1
                        return true
                    }
                    guard admitted else {
                        _ = Darwin.close(clientFD)
                        continue
                    }

                    workerGroup.enter()
                    workerQueue.async { [self] in
                        defer {
                            _ = Darwin.close(clientFD)
                            self.lock.withLock { self.activeWorkers -= 1 }
                            self.workerGroup.leave()
                        }
                        self.handleClient(clientFD: clientFD, wakeFD: wfd)
                    }
                }
            }
        }

        _ = Darwin.close(lfd)
        listenFD = -1
        finish(.failure(DiveError("本地登录回调服务已中断。")))

        workerGroup.notify(queue: acceptQueue) { [self] in
            let (rfd, wfd): (Int32, Int32) = self.lock.withLock {
                let r = self.wakeReadFD
                let w = self.wakeWriteFD
                self.wakeReadFD = -1
                self.wakeWriteFD = -1
                return (r, w)
            }
            if rfd >= 0 { _ = Darwin.close(rfd) }
            if wfd >= 0 { _ = Darwin.close(wfd) }
        }
    }

    private func handleClient(clientFD: Int32, wakeFD: Int32) {
        let headData = readRequestHead(clientFD: clientFD, wakeFD: wakeFD)
        if headData.isEmpty && lock.withLock({ stopped }) {
            return
        }
        let rawHead = String(decoding: headData, as: UTF8.self)
        let parsed = ChatGPTSubscriptionManager.parseCallbackHTTPRequest(
            rawHead,
            port: port,
            expectedState: expectedState,
            existingClientID: existingClientID
        )

        let statusLine: String
        let message: String
        switch parsed {
        case .ignored(let reason):
            statusLine = "404 Not Found"
            message = reason
        case .failed(let reason):
            statusLine = "200 OK"
            message = reason
        case .code:
            statusLine = "200 OK"
            message = "登录成功，可以关闭此页面。"
        }

        let responseBytes = Self.buildHTMLHTTPResponse(statusLine: statusLine, message: message)
        writeAll(clientFD: clientFD, data: responseBytes)
        _ = Darwin.shutdown(clientFD, SHUT_WR)

        switch parsed {
        case .ignored:
            break
        case .failed(let reason):
            finish(.failure(DiveError(reason)))
        case .code(let code, let clientID):
            finish(.success((code: code, clientID: clientID)))
        }
    }

    private func readRequestHead(clientFD: Int32, wakeFD: Int32) -> Data {
        var data = Data()
        data.reserveCapacity(2048)
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(Self.clientReadTimeoutSeconds)
        let crlfcrlf: [UInt8] = [13, 10, 13, 10]

        while data.count < Self.maxHeadBytes {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            let timeoutMs = Int32(min(max(remaining * 1000.0, 1.0), 10_000.0))

            var pfds = [
                pollfd(fd: clientFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0)
            ]
            let rc = Darwin.poll(&pfds, 2, timeoutMs)
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 { break }
            if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                break
            }
            if (pfds[0].revents & Int16(POLLIN | POLLHUP)) != 0 {
                let toRead = min(chunk.count, Self.maxHeadBytes - data.count)
                let n = Darwin.read(clientFD, &chunk, toRead)
                if n > 0 {
                    data.append(chunk, count: n)
                    if data.range(of: Data(crlfcrlf)) != nil {
                        break
                    }
                } else if n == 0 {
                    break
                } else {
                    let err = errno
                    if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                    break
                }
            } else {
                break
            }
        }
        return data
    }

    private func writeAll(clientFD: Int32, data: Data) {
        let deadline = Date().addingTimeInterval(Self.clientWriteTimeoutSeconds)
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { return }
                let n = Darwin.write(clientFD, base.advanced(by: offset), rawBuf.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        let timeoutMs = Int32(min(max(remaining * 1000.0, 1.0), 5_000.0))
                        var pfd = pollfd(fd: clientFD, events: Int16(POLLOUT), revents: 0)
                        let rc = Darwin.poll(&pfd, 1, timeoutMs)
                        if rc <= 0 { return }
                        continue
                    }
                    return
                } else {
                    return
                }
            }
        }
    }

    private static func buildHTMLHTTPResponse(statusLine: String, message: String) -> Data {
        let script = "history.replaceState(null,'','/')"
        let scriptHash = Data(SHA256.hash(data: Data(script.utf8))).base64EncodedString()
        let safeTitle = htmlEscape(ChatGPTSubscriptionManager.appNameHint)
        let safeMessage = htmlEscape(message)
        let page = "<!doctype html><meta charset=utf-8><title>\(safeTitle)</title><body style='font:18px system-ui;margin:18vh auto;max-width:32rem'>\(safeMessage)<script>\(script)</script>"
        let pageByteCount = page.utf8.count
        let header =
            "HTTP/1.1 \(statusLine)\r\n" +
            "Content-Type: text/html; charset=utf-8\r\n" +
            "Content-Length: \(pageByteCount)\r\n" +
            "Cache-Control: no-store\r\n" +
            "Referrer-Policy: no-referrer\r\n" +
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'sha256-\(scriptHash)'\r\n" +
            "Connection: close\r\n\r\n"
        var bytes = Data()
        bytes.reserveCapacity(header.utf8.count + pageByteCount)
        bytes.append(contentsOf: header.utf8)
        bytes.append(contentsOf: page.utf8)
        return bytes
    }

    private static func htmlEscape(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&#39;")
            default: out.append(ch)
            }
        }
        return out
    }

    private static func setNonBlocking(_ fd: Int32) {
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }
}
