import CryptoKit
import Foundation

/// Structured errors for Mode-A stateless persistent Responses WebSocket transport.
enum ResponsesWebSocketError: LocalizedError, Equatable, Sendable {
    case chatGPTSubscriptionBlocked
    case hedgeLaneNotAllowed
    case invalidEndpoint
    case circuitOpen
    case busyFallbackToHTTP
    case transportFailed(String)

    var errorDescription: String? {
        switch self {
        case .chatGPTSubscriptionBlocked:
            return "Responses WebSocket 仅支持 OpenAI API Key，不支持 ChatGPT 订阅账号（SIWC）。"
        case .hedgeLaneNotAllowed:
            return "Responses WebSocket 仅服务主通道，对冲请求必须使用独立 HTTPS SSE 会话。"
        case .invalidEndpoint:
            return "无法解析有效的 Responses WebSocket 地址。"
        case .circuitOpen:
            return "Responses WebSocket 熔断中，已回退至 HTTPS SSE。"
        case .busyFallbackToHTTP:
            return "Responses WebSocket 通道正忙，已回退至 HTTPS SSE。"
        case .transportFailed(let detail):
            return "Responses WebSocket 传输失败：\(detail)"
        }
    }
}

/// Injectable WebSocket transport abstraction for deterministic unit testing of `ResponsesWebSocketClient`.
protocol ResponsesWSTransport: AnyObject, Sendable {
    func connect()
    func sendText(_ text: String) async throws
    func receiveData(timeoutSec: Double) async throws -> Data
    func close()
}

extension ResponsesWSTransport {
    var isConnectedOrConnecting: Bool { true }
}

private final class ResponsesWSURLSessionDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var capturedCloseCode: URLSessionWebSocketTask.CloseCode = .invalid
    private var capturedCloseReason: Data?
    private var closedOrFailed = false

    var closeInfo: (code: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.withLock { (capturedCloseCode, capturedCloseReason) }
    }

    var isClosedOrFailed: Bool {
        lock.withLock { closedOrFailed }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        lock.withLock {
            capturedCloseCode = closeCode
            capturedCloseReason = reason
            closedOrFailed = true
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        _ = error
        lock.withLock {
            closedOrFailed = true
        }
    }
}

final class URLSessionResponsesWSTransport: ResponsesWSTransport, @unchecked Sendable {
    private let session: URLSession
    private let delegate: ResponsesWSURLSessionDelegate
    private let socket: URLSessionWebSocketTask
    private let stateLock = NSLock()
    private var locallyClosed = false

    init(url: URL, apiKey: String) {
        let conf = URLSessionConfiguration.ephemeral
        conf.urlCache = nil
        conf.httpCookieStorage = nil
        conf.urlCredentialStorage = nil
        conf.timeoutIntervalForRequest = 20
        let delegate = ResponsesWSURLSessionDelegate()
        self.delegate = delegate
        self.session = URLSession(configuration: conf, delegate: delegate, delegateQueue: nil)
        var req = URLRequest(url: url)
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = 8 * 1024 * 1024
        self.socket = task
    }

    deinit {
        close()
    }

    var isConnectedOrConnecting: Bool {
        !stateLock.withLock { locallyClosed }
            && !delegate.isClosedOrFailed
            && socket.state != .completed
            && socket.state != .canceling
    }

    func connect() {
        socket.resume()
    }

    func sendText(_ text: String) async throws {
        guard !Task.isCancelled, !stateLock.withLock({ locallyClosed }) else {
            throw CancellationError()
        }
        do {
            try await socket.send(.string(text))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled || stateLock.withLock({ locallyClosed }) {
                throw CancellationError()
            }
            let status = (socket.response as? HTTPURLResponse)?.statusCode ?? 0
            let info = delegate.closeInfo
            let reason = info.reason.flatMap { String(data: $0, encoding: .utf8) }
            throw BailianRealtimeSocket.classifyTransportError(
                error,
                httpStatus: status,
                closeCode: info.code,
                closeReason: reason
            )
        }
    }

    func receiveData(timeoutSec: Double) async throws -> Data {
        guard !Task.isCancelled, !stateLock.withLock({ locallyClosed }) else {
            throw CancellationError()
        }
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await self.socket.receive()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if Task.isCancelled || self.stateLock.withLock({ self.locallyClosed }) {
                        throw CancellationError()
                    }
                    let status = (self.socket.response as? HTTPURLResponse)?.statusCode ?? 0
                    let info = self.delegate.closeInfo
                    let reason = info.reason.flatMap { String(data: $0, encoding: .utf8) }
                    throw BailianRealtimeSocket.classifyTransportError(
                        error,
                        httpStatus: status,
                        closeCode: info.code,
                        closeReason: reason
                    )
                }
                switch message {
                case .string(let s): return Data(s.utf8)
                case .data(let d): return d
                @unknown default:
                    throw DiveError("未知 Responses WebSocket 消息类型。")
                }
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(max(1, Int(timeoutSec * 1000))))
                if Task.isCancelled || self.stateLock.withLock({ self.locallyClosed }) {
                    throw CancellationError()
                }
                let status = (self.socket.response as? HTTPURLResponse)?.statusCode ?? 0
                let info = self.delegate.closeInfo
                let reason = info.reason.flatMap { String(data: $0, encoding: .utf8) }
                throw RealtimeTransportError(
                    httpStatus: status,
                    closeCode: info.code,
                    closeReason: reason,
                    underlyingDescription: "等待 Responses WebSocket 响应超时（\(Int(timeoutSec))s）",
                    isRetryable: status != 401 && status != 403
                )
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                if Task.isCancelled || stateLock.withLock({ locallyClosed }) {
                    throw CancellationError()
                }
                throw RealtimeTransportError(
                    underlyingDescription: "Responses WebSocket 连接已中断",
                    isRetryable: true
                )
            }
            return first
        }
    }

    func close() {
        stateLock.withLock { locallyClosed = true }
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}

/// Phase-3 Mode-A Stateless ZDR Persistent WebSocket client for API-Key OpenAI `.responses`
/// (`wss://api.openai.com/v1/responses`).
///
/// Design invariants:
/// - Hard-blocks `isChatGPTSubscription == true` and JWT OAuth tokens.
/// - Mode A ONLY: wraps stateless `SharedVisionKVSession` Responses payload into
///   `{"type": "response.create", "store": false, ...}`, explicitly stripping `"stream"` and
///   stripping/forbidding `"previous_response_id"` (zero server-side `O(N²)` screenshot chaining).
/// - Feeds each inbound SSE-equivalent JSON event directly into `onEventData` (compatible with `ReplyStream.add(_:)`).
/// - Preserves independent `hedgeSession`: never multiplexes hedge lanes onto this socket.
/// - Immediate socket rotation via `invalidateAndRotate(reason:)` on `ephemeralSurface`, `stop()`,
///   `endListening()`, or `120s` idle; opens a `60s` circuit breaker on transport error for seamless HTTPS SSE fallback.
actor ResponsesWebSocketClient {
    typealias TransportFactory = @Sendable (_ url: URL, _ apiKey: String) throws -> any ResponsesWSTransport

    static let defaultIdleTimeoutSeconds: TimeInterval = 120
    static let defaultCircuitBreakerSeconds: TimeInterval = 60
    static let defaultPrewarmThrottleSeconds: TimeInterval = 10

    enum InvalidationReason: String, Sendable {
        case ephemeralSurface
        case stop
        case endListening
        case idleTimeout
        case authChanged
        case endpointChanged
        case transportError
        case abortedMidStream
        case manual
    }

    private struct ConnectionSignature: Equatable {
        let urlString: String
        let keyDigest: String

        init(url: URL, apiKey: String) {
            self.urlString = url.absoluteString
            let digest = SHA256.hash(data: Data(apiKey.utf8))
            self.keyDigest = digest.map { String(format: "%02x", $0) }.joined()
        }
    }

    private static let terminalEventTypes: Set<String> = [
        "response.completed",
        "response.incomplete",
        "response.failed",
        "error"
    ]

    private let idleTimeoutSeconds: TimeInterval
    private let circuitBreakerSeconds: TimeInterval
    private let prewarmThrottleSeconds: TimeInterval
    private let transportFactory: TransportFactory

    private var activeTransport: (any ResponsesWSTransport)?
    private var activeSignature: ConnectionSignature?
    private var lastActivityAt: Date?
    private var lastPrewarmAt: Date?
    private var idleReaperTask: Task<Void, Never>?
    private var inFlightTurnID: UUID?
    private var activeGeneration: UInt64 = 0
    private var circuitOpenUntil: Date?
    private(set) var rotationCount: Int = 0
    private(set) var lastInvalidationReason: InvalidationReason?

    var hasOpenSocket: Bool { activeTransport != nil }
    var circuitOpenUntilDate: Date? { circuitOpenUntil }

    init(
        idleTimeoutSeconds: TimeInterval = ResponsesWebSocketClient.defaultIdleTimeoutSeconds,
        circuitBreakerSeconds: TimeInterval = ResponsesWebSocketClient.defaultCircuitBreakerSeconds,
        prewarmThrottleSeconds: TimeInterval = ResponsesWebSocketClient.defaultPrewarmThrottleSeconds,
        transportFactory: @escaping TransportFactory = { url, apiKey in
            URLSessionResponsesWSTransport(url: url, apiKey: apiKey)
        }
    ) {
        self.idleTimeoutSeconds = max(0.05, idleTimeoutSeconds)
        self.circuitBreakerSeconds = max(0.05, circuitBreakerSeconds)
        self.prewarmThrottleSeconds = max(0.05, prewarmThrottleSeconds)
        self.transportFactory = transportFactory
    }

    deinit {
        idleReaperTask?.cancel()
        activeTransport?.close()
    }

    /// Pure Mode-A envelope builder: forces `type: "response.create"` and `store: false`,
    /// strips `"stream"`, `"stream_options"`, `"previous_response_id"`, `"conversation"`, and `"background"`.
    static func buildModeAEnvelope(from responsesPayload: [String: Any]) -> [String: Any] {
        var envelope = responsesPayload
        envelope.removeValue(forKey: "stream")
        envelope.removeValue(forKey: "stream_options")
        envelope.removeValue(forKey: "previous_response_id")
        envelope.removeValue(forKey: "conversation")
        envelope.removeValue(forKey: "background")
        envelope["type"] = "response.create"
        envelope["store"] = false
        return envelope
    }

    func isCircuitOpen(now: Date = Date()) -> Bool {
        guard let until = circuitOpenUntil else { return false }
        if now < until { return true }
        circuitOpenUntil = nil
        return false
    }

    func resetCircuitBreaker() {
        circuitOpenUntil = nil
    }

    /// Immediately closes any active WebSocket and resets session binding so the next eligible call opens fresh.
    func invalidateAndRotate(reason: InvalidationReason) {
        activeGeneration &+= 1
        idleReaperTask?.cancel()
        idleReaperTask = nil
        let hadSocket = activeTransport != nil
        activeTransport?.close()
        activeTransport = nil
        activeSignature = nil
        lastActivityAt = nil
        inFlightTurnID = nil
        lastInvalidationReason = reason
        if hadSocket {
            rotationCount += 1
        }
    }

    /// Pre-opens and holds the persistent TLS+WSS socket cleanly so the first foreground
    /// Responses turn hits an already-warmed connection (`isCircuitOpen`, non-SIWC, 10s throttle).
    func prewarm(wsURL: URL, apiKey: String, isChatGPTSubscription: Bool = false) {
        prewarm(wsURL: wsURL, apiKey: apiKey, isChatGPTSubscription: isChatGPTSubscription, now: Date())
    }

    func prewarm(wsURL: URL, apiKey: String, isChatGPTSubscription: Bool = false, now: Date) {
        guard !isChatGPTSubscription else { return }
        guard wsURL.user == nil, wsURL.password == nil,
              let canonicalURL = LiveWireDialect.openAIResponsesWSURL(baseURL: wsURL.absoluteString),
              let scheme = canonicalURL.scheme?.lowercased(),
              let host = canonicalURL.host, !host.isEmpty else {
            return
        }
        let isLocal = Endpoint.isLocalHost(host)
        guard scheme == "wss" || (scheme == "ws" && isLocal) else {
            return
        }
        guard !LiveWireDialect.looksLikeSIWCOAuthToken(apiKey),
              let cleanKey = try? LiveWireDialect.validateOpenAIAPIKey(
                  apiKey,
                  isChatGPTSubscription: false,
                  endpoint: canonicalURL.absoluteString
              ) else {
            return
        }
        guard !isCircuitOpen(now: now), inFlightTurnID == nil else {
            return
        }

        if let last = lastActivityAt, now.timeIntervalSince(last) >= idleTimeoutSeconds {
            invalidateAndRotate(reason: .idleTimeout)
        }
        let signature = ConnectionSignature(url: canonicalURL, apiKey: cleanKey)
        if let existingSig = activeSignature, existingSig != signature {
            invalidateAndRotate(reason: existingSig.urlString != signature.urlString ? .endpointChanged : .authChanged)
        }
        if let existing = activeTransport {
            if existing.isConnectedOrConnecting {
                return
            }
            invalidateAndRotate(reason: .transportError)
        }
        if let lastPrewarmAt, now.timeIntervalSince(lastPrewarmAt) < prewarmThrottleSeconds {
            return
        }
        lastPrewarmAt = now

        do {
            let created = try transportFactory(canonicalURL, cleanKey)
            created.connect()
            activeTransport = created
            activeSignature = signature
            lastActivityAt = now
            scheduleIdleReaper(for: created, generation: activeGeneration)
        } catch {
            // Speculative prewarm error stays silent (throttled for 10s) without tripping circuit breaker.
        }
    }

    /// Executes a single stateless Mode-A Responses turn over the persistent WebSocket and streams
    /// each SSE-equivalent JSON event directly into `onEventData`.
    /// - Parameter onEventData: Receives raw UTF-8 JSON event bytes (directly compatible with `ReplyStream.add(_:)`).
    ///   Return `true` once the caller's stream has reached completion, or `false` to continue receiving.
    func sendStatelessResponse(
        baseURL: String,
        apiKey: String,
        isChatGPTSubscription: Bool,
        isHedge: Bool = false,
        payload: [String: Any],
        receiveTimeoutSec: Double = 45,
        now: Date = Date(),
        onEventData: @escaping @Sendable (Data) async throws -> Bool
    ) async throws {
        let wallAnchor = Date()
        let currentClock: () -> Date = {
            now.addingTimeInterval(max(0, Date().timeIntervalSince(wallAnchor)))
        }

        // Hard-block ChatGPT subscription (SIWC) & hedge lanes.
        guard !isChatGPTSubscription else {
            throw ResponsesWebSocketError.chatGPTSubscriptionBlocked
        }
        guard !isHedge else {
            throw ResponsesWebSocketError.hedgeLaneNotAllowed
        }
        if LiveWireDialect.looksLikeSIWCOAuthToken(apiKey) {
            throw ResponsesWebSocketError.chatGPTSubscriptionBlocked
        }
        let cleanKey = try LiveWireDialect.validateOpenAIAPIKey(
            apiKey,
            isChatGPTSubscription: false,
            endpoint: baseURL
        )
        guard let wsURL = LiveWireDialect.openAIResponsesWSURL(baseURL: baseURL) else {
            throw ResponsesWebSocketError.invalidEndpoint
        }
        if isCircuitOpen(now: currentClock()) {
            throw ResponsesWebSocketError.circuitOpen
        }
        guard inFlightTurnID == nil else {
            throw ResponsesWebSocketError.busyFallbackToHTTP
        }

        // Rotate if idle >= 120s or endpoint/credential changed.
        if let last = lastActivityAt, currentClock().timeIntervalSince(last) >= idleTimeoutSeconds {
            invalidateAndRotate(reason: .idleTimeout)
        }
        let signature = ConnectionSignature(url: wsURL, apiKey: cleanKey)
        if let existingSig = activeSignature, existingSig != signature {
            invalidateAndRotate(reason: existingSig.urlString != signature.urlString ? .endpointChanged : .authChanged)
        }
        if let existing = activeTransport, !existing.isConnectedOrConnecting {
            invalidateAndRotate(reason: .transportError)
        }

        idleReaperTask?.cancel()
        idleReaperTask = nil

        let envelope = Self.buildModeAEnvelope(from: payload)
        let encodedData = try JSONSerialization.data(withJSONObject: envelope, options: [.withoutEscapingSlashes])
        let encodedText = String(decoding: encodedData, as: UTF8.self)

        let transport: any ResponsesWSTransport
        if let existing = activeTransport {
            transport = existing
        } else {
            do {
                let created = try transportFactory(wsURL, cleanKey)
                created.connect()
                activeTransport = created
                activeSignature = signature
                transport = created
            } catch {
                openCircuitBreaker(at: currentClock(), reason: .transportError)
                throw ResponsesWebSocketError.transportFailed(error.localizedDescription)
            }
        }

        let turnID = UUID()
        let myGen = activeGeneration
        let myTransport = transport
        inFlightTurnID = turnID
        var reachedTerminalEvent = false
        defer {
            if inFlightTurnID == turnID {
                inFlightTurnID = nil
            }
            if reachedTerminalEvent && activeTransport === myTransport && activeGeneration == myGen {
                lastActivityAt = currentClock()
                scheduleIdleReaper(for: myTransport, generation: myGen)
            } else if activeTransport === myTransport && activeGeneration == myGen {
                // Never leave unread frames from a cancelled or mid-stream-failed turn on a reused socket.
                invalidateAndRotate(reason: .abortedMidStream)
            }
        }

        do {
            try await myTransport.sendText(encodedText)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard activeTransport === myTransport,
                  activeGeneration == myGen,
                  inFlightTurnID == turnID,
                  !Task.isCancelled else {
                throw CancellationError()
            }
            openCircuitBreaker(at: currentClock(), reason: .transportError)
            throw ResponsesWebSocketError.transportFailed(error.localizedDescription)
        }

        while true {
            try Task.checkCancellation()
            let data: Data
            do {
                data = try await myTransport.receiveData(timeoutSec: receiveTimeoutSec)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard activeTransport === myTransport,
                      activeGeneration == myGen,
                      inFlightTurnID == turnID,
                      !Task.isCancelled else {
                    throw CancellationError()
                }
                openCircuitBreaker(at: currentClock(), reason: .transportError)
                throw ResponsesWebSocketError.transportFailed(error.localizedDescription)
            }

            let eventType = Self.extractEventType(from: data)
            let isTerminal = eventType.map { Self.terminalEventTypes.contains($0) } ?? false

            let done: Bool
            do {
                done = try await onEventData(data)
            } catch {
                // Semantic / consumer error on a terminal event keeps circuit closed;
                // mid-stream consumer error rotates socket in defer without opening circuit breaker.
                if isTerminal {
                    reachedTerminalEvent = true
                }
                throw error
            }

            if done || isTerminal {
                reachedTerminalEvent = true
                return
            }
        }
    }

    private func openCircuitBreaker(at now: Date, reason: InvalidationReason) {
        invalidateAndRotate(reason: reason)
        circuitOpenUntil = now.addingTimeInterval(circuitBreakerSeconds)
    }

    private func scheduleIdleReaper(for transport: any ResponsesWSTransport, generation: UInt64) {
        idleReaperTask?.cancel()
        let delaySeconds = idleTimeoutSeconds
        idleReaperTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delaySeconds))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.expireIfStillHolding(transport, generation: generation)
        }
    }

    private func expireIfStillHolding(_ transport: any ResponsesWSTransport, generation: UInt64) {
        guard inFlightTurnID == nil, activeTransport === transport, activeGeneration == generation else { return }
        invalidateAndRotate(reason: .idleTimeout)
    }

    private static func extractEventType(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return root["type"] as? String
    }
}
