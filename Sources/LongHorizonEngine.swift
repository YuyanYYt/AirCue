import Carbon
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Process-Group Orphan-Proof Shell Executor

struct ShellExecResult: Equatable, Sendable {
    let command: String
    let cwd: String
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let combinedOutput: String
    let timedOut: Bool
    let cancelled: Bool
    let durationMs: Int
    let timeoutSeconds: Int

    var succeeded: Bool { !timedOut && !cancelled && exitCode == 0 }
}

final class ActiveShellController: @unchecked Sendable {
    static let maxStreamCaptureBytes = 32 * 1024
    static let streamHeadCapBytes = 16 * 1024
    static let streamTailCapBytes = 16 * 1024
    static let maxFormattedOutputBytes = 6144
    static let formattedHeadBytes = 1536
    static let formattedTailBytes = 4352
    static let defaultTimeoutSeconds = 30
    static let longMediaTimeoutSeconds = 120
    static let killWatchdogGraceMs = 250

    private static let longMediaRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\b(ffmpeg|ffprobe|python3|handbrakecli|swift|cargo|sips|whisper|blender|make)\b"#,
        options: [.caseInsensitive]
    )

    private final class ProcessLifecycle: @unchecked Sendable {
        let attempt: UUID
        let runID: UUID
        let pgid: pid_t
        private let lock = NSLock()
        private var _timedOut = false
        private var _cancelled = false
        private var _cancelledByTask = false
        private var _reaped = false
        private var _groupEmpty = false
        private var _terminating = false

        init(attempt: UUID, runID: UUID, pgid: pid_t) {
            self.attempt = attempt
            self.runID = runID
            self.pgid = pgid
        }

        var timedOut: Bool { lock.withLock { _timedOut } }
        var cancelled: Bool { lock.withLock { _cancelled } }
        var cancelledByTask: Bool { lock.withLock { _cancelledByTask } }
        var isReaped: Bool { lock.withLock { _reaped } }
        var isGroupEmpty: Bool { lock.withLock { _groupEmpty } }

        func beginTerminatingIfNeeded() -> Bool {
            lock.withLock {
                guard !_groupEmpty, !_terminating else { return false }
                _terminating = true
                return true
            }
        }

        func markTimedOutIfActive() -> Bool {
            lock.withLock {
                guard !_reaped, !_cancelled, !_timedOut else { return false }
                _timedOut = true
                return true
            }
        }

        func markCancelled(byTask: Bool = false) -> Bool {
            lock.withLock {
                if byTask { _cancelledByTask = true }
                guard !_reaped else { return false }
                let first = !_cancelled
                _cancelled = true
                return first
            }
        }

        func markReaped() {
            lock.withLock { _reaped = true }
        }

        func markGroupEmpty() {
            lock.withLock { _groupEmpty = true }
        }
    }

    private final class PipeStreamCollector: @unchecked Sendable {
        private let fd: Int32
        private let lock = NSLock()
        private var headBytes: [UInt8] = []
        private var tailRing: [UInt8] = []
        private var tailWritePos = 0
        private var tailFull = false
        private var totalBytes = 0
        private var stopRequested = false
        private let doneSemaphore = DispatchSemaphore(value: 0)

        init(fd: Int32) {
            self.fd = fd
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
        }

        func startReading() {
            let thread = Thread { [self] in
                self.readLoop()
            }
            thread.qualityOfService = .utility
            thread.name = "com.aircue.shell-pipe-reader"
            thread.start()
        }

        func requestStop() {
            lock.withLock { stopRequested = true }
        }

        private func shouldStop() -> Bool {
            lock.withLock { stopRequested }
        }

        private func readLoop() {
            defer {
                Darwin.close(fd)
                doneSemaphore.signal()
            }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while !shouldStop() {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
                let ready = Darwin.poll(&pfd, 1, 50)
                if ready == 0 {
                    continue
                }
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if (pfd.revents & Int16(POLLIN)) != 0 {
                    while true {
                        let n = buffer.withUnsafeMutableBytes { raw -> Int in
                            guard let base = raw.baseAddress else { return -1 }
                            return Darwin.read(fd, base, raw.count)
                        }
                        if n > 0 {
                            append(Array(buffer[0..<n]))
                        } else if n == 0 {
                            return
                        } else {
                            if errno == EINTR { continue }
                            if errno == EAGAIN || errno == EWOULDBLOCK { break }
                            return
                        }
                    }
                }
                if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                    break
                }
            }
        }

        private func append(_ chunk: [UInt8]) {
            lock.withLock {
                totalBytes += chunk.count
                var offset = 0
                if headBytes.count < ActiveShellController.streamHeadCapBytes {
                    let take = min(chunk.count, ActiveShellController.streamHeadCapBytes - headBytes.count)
                    headBytes.append(contentsOf: chunk[0..<take])
                    offset = take
                }
                guard offset < chunk.count else { return }
                let cap = ActiveShellController.streamTailCapBytes
                if tailRing.capacity < cap {
                    tailRing.reserveCapacity(cap)
                }
                for idx in offset..<chunk.count {
                    let byte = chunk[idx]
                    if tailRing.count < cap {
                        tailRing.append(byte)
                    } else {
                        tailRing[tailWritePos] = byte
                        tailWritePos = (tailWritePos + 1) % cap
                        tailFull = true
                    }
                }
            }
        }

        func waitAndDecodeAsync(graceTimeoutMs: Int = 200) async -> (text: String, totalBytes: Int, droppedMiddleBytes: Int) {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let result = self.waitAndDecode(graceTimeoutMs: graceTimeoutMs)
                    continuation.resume(returning: result)
                }
            }
        }

        func waitAndDecode(graceTimeoutMs: Int = 200) -> (text: String, totalBytes: Int, droppedMiddleBytes: Int) {
            if doneSemaphore.wait(timeout: .now() + .milliseconds(max(10, graceTimeoutMs))) == .timedOut {
                // Signal reader thread to exit poll loop and close fd so detached grandchildren never leak threads/fds.
                requestStop()
                _ = doneSemaphore.wait(timeout: .now() + .milliseconds(80))
            }
            return lock.withLock {
                if totalBytes <= headBytes.count + tailRing.count && !tailFull {
                    var combined = headBytes
                    combined.append(contentsOf: tailRing)
                    return (String(decoding: combined, as: UTF8.self), totalBytes, 0)
                }
                let orderedTail: [UInt8]
                if !tailFull {
                    orderedTail = tailRing
                } else {
                    orderedTail = Array(tailRing[tailWritePos...]) + Array(tailRing[..<tailWritePos])
                }
                // Drop at most 3 UTF-8 continuation bytes (10xxxxxx) at the ring splice boundary
                var validStart = 0
                while validStart < min(3, orderedTail.count) && (orderedTail[validStart] & 0xC0) == 0x80 {
                    validStart += 1
                }
                let cleanTailSlice = Array(orderedTail[validStart...])
                let keptCount = headBytes.count + cleanTailSlice.count
                let dropped = max(0, totalBytes - keptCount)
                let headStr = String(decoding: headBytes, as: UTF8.self)
                let tailStr = String(decoding: cleanTailSlice, as: UTF8.self)
                let merged = headStr + "\n...[truncated \(dropped) bytes]...\n" + tailStr
                return (merged, totalBytes, dropped)
            }
        }
    }

    private let lock = NSLock()
    private var launchEpoch: UInt64 = 0
    private var active: [UUID: ProcessLifecycle] = [:]

    var currentLaunchEpoch: UInt64 {
        lock.withLock { launchEpoch }
    }

    func activePGID(for attempt: UUID) -> pid_t? {
        lock.withLock {
            active.values.first(where: { $0.attempt == attempt && !$0.isReaped })?.pgid
        }
    }

    static func isLongMediaCommand(_ command: String) -> Bool {
        let trimmed = command.trimmed
        guard !trimmed.isEmpty, let regex = longMediaRegex else { return false }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        return regex.firstMatch(in: trimmed, range: range) != nil
    }

    static func resolvedTimeoutSeconds(for command: String, requested: Int?) -> Int {
        if let requested {
            return max(1, min(longMediaTimeoutSeconds, requested))
        }
        return isLongMediaCommand(command) ? longMediaTimeoutSeconds : defaultTimeoutSeconds
    }

    /// Formats shell output up to `maxBytes` (default 6144 = 1536B head + truncation marker + 4352B tail)
    /// using strictly UTF-8 character-safe slicing and secret redaction.
    static func formatTruncatedOutput(_ text: String, maxBytes: Int = maxFormattedOutputBytes) -> String {
        let safeLimit = max(0, maxBytes)
        let clean = text.redacted
        guard safeLimit > 0 else { return "" }
        guard clean.utf8.count > safeLimit else { return clean }

        if safeLimit < 96 {
            return utf8SafePrefix(clean, maxBytes: safeLimit).redacted
        }

        let headCap: Int
        let tailCap: Int
        if safeLimit >= maxFormattedOutputBytes {
            headCap = formattedHeadBytes
            tailCap = formattedTailBytes
        } else {
            let markerReserve = 42
            let avail = max(16, safeLimit - markerReserve)
            headCap = max(8, (avail * formattedHeadBytes) / (formattedHeadBytes + formattedTailBytes))
            tailCap = max(8, avail - headCap)
        }

        var head = utf8SafePrefix(clean, maxBytes: headCap)
        var tail = utf8SafeSuffix(clean, maxBytes: tailCap)
        var omitted = max(1, clean.utf8.count - head.utf8.count - tail.utf8.count)
        var marker = "\n...[truncated \(omitted) bytes]...\n"

        // Guarantee combined UTF-8 byte count never exceeds `safeLimit`
        while head.utf8.count + marker.utf8.count + tail.utf8.count > safeLimit {
            let excess = head.utf8.count + marker.utf8.count + tail.utf8.count - safeLimit
            if tail.utf8.count > head.utf8.count && tail.utf8.count > excess + 4 {
                tail = utf8SafeSuffix(tail, maxBytes: tail.utf8.count - excess)
            } else if head.utf8.count > excess + 4 {
                head = utf8SafePrefix(head, maxBytes: head.utf8.count - excess)
            } else {
                return utf8SafePrefix(clean, maxBytes: safeLimit).redacted
            }
            omitted = max(1, clean.utf8.count - head.utf8.count - tail.utf8.count)
            marker = "\n...[truncated \(omitted) bytes]...\n"
        }

        return (head + marker + tail).redacted
    }

    private static func utf8SafePrefix(_ s: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if s.utf8.count <= maxBytes { return s }
        let utf8 = s.utf8
        var idx = utf8.index(utf8.startIndex, offsetBy: maxBytes)
        var steps = 0
        while idx > utf8.startIndex && idx.samePosition(in: s) == nil && steps < 32 {
            idx = utf8.index(before: idx)
            steps += 1
        }
        if let charIdx = idx.samePosition(in: s) {
            return String(s[..<charIdx])
        }
        // Fallback to UnicodeScalar boundary if grapheme cluster exceeded 32 bytes
        idx = utf8.index(utf8.startIndex, offsetBy: maxBytes)
        while idx > utf8.startIndex && idx.samePosition(in: s.unicodeScalars) == nil {
            idx = utf8.index(before: idx)
        }
        if let scalarIdx = idx.samePosition(in: s.unicodeScalars) {
            return String(s.unicodeScalars[..<scalarIdx])
        }
        return ""
    }

    private static func utf8SafeSuffix(_ s: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if s.utf8.count <= maxBytes { return s }
        let utf8 = s.utf8
        var idx = utf8.index(utf8.endIndex, offsetBy: -maxBytes)
        var steps = 0
        while idx < utf8.endIndex && idx.samePosition(in: s) == nil && steps < 32 {
            idx = utf8.index(after: idx)
            steps += 1
        }
        if let charIdx = idx.samePosition(in: s) {
            return String(s[charIdx...])
        }
        idx = utf8.index(utf8.endIndex, offsetBy: -maxBytes)
        while idx < utf8.endIndex && idx.samePosition(in: s.unicodeScalars) == nil {
            idx = utf8.index(after: idx)
        }
        if let scalarIdx = idx.samePosition(in: s.unicodeScalars) {
            return String(s.unicodeScalars[scalarIdx...])
        }
        return ""
    }

    func cancel(attempt: UUID) {
        let targets: [ProcessLifecycle] = lock.withLock {
            launchEpoch &+= 1
            let matched = active.values.filter { $0.attempt == attempt }
            for proc in matched {
                active.removeValue(forKey: proc.runID)
            }
            return matched
        }
        for proc in targets {
            if proc.markCancelled(byTask: false) {
                terminateProcessGroup(proc)
            }
        }
    }

    func cancelAll() {
        let targets: [ProcessLifecycle] = lock.withLock {
            launchEpoch &+= 1
            let all = Array(active.values)
            active.removeAll()
            return all
        }
        for proc in targets {
            if proc.markCancelled(byTask: false) {
                terminateProcessGroup(proc)
            }
        }
    }

    func execute(
        command: String,
        cwd: String? = nil,
        timeoutSeconds: Int? = nil,
        attempt: UUID = UUID()
    ) async throws -> ShellExecResult {
        try Task.checkCancellation()
        let trimmedCmd = command.trimmed
        guard !trimmedCmd.isEmpty else {
            throw DiveError("Shell 命令不能为空。")
        }

        let resolvedCwd = try Self.resolveWorkingDirectory(cwd)
        let timeoutSec = Self.resolvedTimeoutSeconds(for: trimmedCmd, requested: timeoutSeconds)

        var outFds: [Int32] = [-1, -1]
        var errFds: [Int32] = [-1, -1]
        guard pipe(&outFds) == 0 else {
            throw DiveError("无法创建 stdout 管道。")
        }
        guard pipe(&errFds) == 0 else {
            Darwin.close(outFds[0])
            Darwin.close(outFds[1])
            throw DiveError("无法创建 stderr 管道。")
        }
        let outRead = outFds[0], outWrite = outFds[1]
        let errRead = errFds[0], errWrite = errFds[1]

        for fd in [outRead, outWrite, errRead, errWrite] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outWrite, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errWrite, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&actions, outRead)
        posix_spawn_file_actions_addclose(&actions, outWrite)
        posix_spawn_file_actions_addclose(&actions, errRead)
        posix_spawn_file_actions_addclose(&actions, errWrite)
        _ = posix_spawn_file_actions_addchdir_np(&actions, resolvedCwd)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = ["/bin/zsh", "-c", trimmedCmd]
        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv where ptr != nil { free(ptr) }
        }

        let envStrings = Self.buildEnvironment()
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cEnvp where ptr != nil { free(ptr) }
        }

        let runID = UUID()
        let epochBeforeSpawn = lock.withLock { launchEpoch }
        let startTime = ContinuousClock.now
        var pid: pid_t = 0

        let spawnErr = posix_spawn(&pid, "/bin/zsh", &actions, &attr, &cArgv, &cEnvp)
        // Parent must close write ends immediately so EOF is observable when child exits.
        Darwin.close(outWrite)
        Darwin.close(errWrite)

        guard spawnErr == 0, pid > 1 else {
            Darwin.close(outRead)
            Darwin.close(errRead)
            throw DiveError("启动命令失败（errno \(spawnErr)）。")
        }

        let lifecycle = ProcessLifecycle(attempt: attempt, runID: runID, pgid: pid)

        // Eliminate spawn-vs-cancel race: if launchEpoch changed during posix_spawn or Task cancelled,
        // kill(-pgid, SIGKILL) and reap immediately off the main actor.
        let abortedAtBirth: Bool = lock.withLock {
            if launchEpoch != epochBeforeSpawn || Task.isCancelled {
                return true
            }
            active[runID] = lifecycle
            return false
        }

        if abortedAtBirth {
            _ = lifecycle.markCancelled(byTask: Task.isCancelled)
            _ = Darwin.kill(-pid, SIGKILL)
            _ = Darwin.kill(pid, SIGKILL)
            Darwin.close(outRead)
            Darwin.close(errRead)
            Task.detached(priority: .utility) {
                var status: Int32 = 0
                while Darwin.waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                lifecycle.markReaped()
            }
            throw CancellationError()
        }

        let outCollector = PipeStreamCollector(fd: outRead)
        let errCollector = PipeStreamCollector(fd: errRead)
        outCollector.startReading()
        errCollector.startReading()

        let timeoutTask = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSec))
            guard !Task.isCancelled else { return }
            if lifecycle.markTimedOutIfActive() {
                self?.terminateProcessGroup(lifecycle)
            }
        }

        let exitCode: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    var status: Int32 = 0
                    var waited: pid_t = -1
                    while true {
                        waited = Darwin.waitpid(pid, &status, 0)
                        if waited == -1 && errno == EINTR { continue }
                        break
                    }
                    lifecycle.markReaped()
                    self.lock.withLock {
                        _ = self.active.removeValue(forKey: runID)
                    }
                    let groupCheck = Darwin.kill(-pid, 0)
                    let groupStillAlive = (groupCheck == 0) || (groupCheck == -1 && errno == EPERM)
                    if !groupStillAlive {
                        lifecycle.markGroupEmpty()
                    } else {
                        // Clean up lingering background grandchild processes so pipes and groups never orphan.
                        self.terminateProcessGroup(lifecycle)
                    }
                    let code: Int32
                    if waited < 0 {
                        code = lifecycle.timedOut ? 124 : 137
                    } else {
                        let wStatus = status & 0x7f
                        if wStatus == 0 {
                            code = (status >> 8) & 0xff
                        } else if wStatus != 0x7f {
                            code = 128 + wStatus
                        } else {
                            code = 1
                        }
                    }
                    continuation.resume(returning: code)
                }
            }
        } onCancel: {
            _ = self.lock.withLock {
                self.launchEpoch &+= 1
                return self.active.removeValue(forKey: runID)
            }
            if lifecycle.markCancelled(byTask: true) {
                self.terminateProcessGroup(lifecycle)
            }
        }

        timeoutTask.cancel()

        let graceMs = (lifecycle.cancelled || lifecycle.timedOut) ? 50 : 200
        async let outCaptureAsync = outCollector.waitAndDecodeAsync(graceTimeoutMs: graceMs)
        async let errCaptureAsync = errCollector.waitAndDecodeAsync(graceTimeoutMs: graceMs)
        let (outCapture, errCapture) = await (outCaptureAsync, errCaptureAsync)

        if lifecycle.cancelledByTask {
            throw CancellationError()
        }

        let elapsed = startTime.duration(to: .now)
        let elapsedMs = max(0, Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))

        let cleanStdout = Self.formatTruncatedOutput(outCapture.text, maxBytes: Self.maxFormattedOutputBytes)
        let cleanStderr = Self.formatTruncatedOutput(errCapture.text, maxBytes: Self.maxFormattedOutputBytes)

        let combinedRaw: String = {
            if !outCapture.text.isEmpty && !errCapture.text.isEmpty {
                return "[stdout]\n\(outCapture.text)\n[stderr]\n\(errCapture.text)"
            }
            return outCapture.text.isEmpty ? errCapture.text : outCapture.text
        }()
        let cleanCombined = Self.formatTruncatedOutput(combinedRaw, maxBytes: Self.maxFormattedOutputBytes)

        return ShellExecResult(
            command: trimmedCmd.redacted,
            cwd: resolvedCwd.redacted,
            exitCode: exitCode,
            stdout: cleanStdout,
            stderr: cleanStderr,
            combinedOutput: cleanCombined,
            timedOut: lifecycle.timedOut,
            cancelled: lifecycle.cancelled,
            durationMs: elapsedMs,
            timeoutSeconds: timeoutSec
        )
    }

    private func terminateProcessGroup(_ lifecycle: ProcessLifecycle) {
        let pgid = lifecycle.pgid
        guard pgid > 1, lifecycle.beginTerminatingIfNeeded() else { return }
        _ = Darwin.kill(-pgid, SIGTERM)
        if !lifecycle.isReaped {
            _ = Darwin.kill(pgid, SIGTERM)
        }
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(Self.killWatchdogGraceMs))
            guard !lifecycle.isGroupEmpty else { return }
            let probe = Darwin.kill(-pgid, 0)
            if probe == 0 || (probe == -1 && errno == EPERM) {
                _ = Darwin.kill(-pgid, SIGKILL)
                if !lifecycle.isReaped {
                    _ = Darwin.kill(pgid, SIGKILL)
                }
            }
            lifecycle.markGroupEmpty()
        }
    }

    private static func resolveWorkingDirectory(_ raw: String?) throws -> String {
        let trimmed = raw?.trimmed ?? ""
        if trimmed.isEmpty {
            let workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("AirCueWork", isDirectory: true)
            try? FileManager.default.createDirectory(
                at: workDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            return workDir.path
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            throw DiveError("工作目录不存在或不是文件夹：\(trimmed.redacted)")
        }
        return expanded
    }

    private static func buildEnvironment() -> [String] {
        let sensitiveTokens = [
            "API_KEY", "ACCESS_KEY", "SECRET", "TOKEN", "PASSWORD",
            "CREDENTIAL", "PRIVATE_KEY", "AIRCUE_"
        ]
        var env = ProcessInfo.processInfo.environment.filter { key, _ in
            let upper = key.uppercased()
            return !sensitiveTokens.contains { upper.contains($0) }
        }
        let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let currentPath = env["PATH"] ?? ""
        var components = currentPath.split(separator: ":").map(String.init)
        for p in extraPaths where !components.contains(p) {
            components.append(p)
        }
        env["PATH"] = components.joined(separator: ":")
        return env.map { "\($0.key)=\($0.value)" }
    }
}

// MARK: - Pure-RAM Episodic Frame Archive + Uniform Recall

struct ArchivedFrame: Equatable, Sendable {
    let seq: Int
    let step: Int
    let turnIndex: Int
    let threadID: UUID?
    let timestamp: Date
    let bundle: String
    let windowTitle: String
    let label: String
    let note: String
    let jpegData: Data

    init(
        seq: Int,
        step: Int,
        turnIndex: Int = 0,
        threadID: UUID? = nil,
        timestamp: Date,
        bundle: String,
        windowTitle: String,
        label: String,
        note: String,
        jpegData: Data
    ) {
        self.seq = seq
        self.step = step
        self.turnIndex = turnIndex
        self.threadID = threadID
        self.timestamp = timestamp
        self.bundle = bundle
        self.windowTitle = windowTitle
        self.label = label
        self.note = note
        self.jpegData = jpegData
    }
}

enum RecallScope: Equatable, Sendable {
    case currentThread(UUID)
    case session
}

final class EpisodicFrameArchive: @unchecked Sendable {
    typealias Scope = RecallScope

    static let defaultMaxFrames = 24
    static let defaultMaxBytes = 3_000_000
    private static let credentialVaultMarkers = [
        "keychainaccess", "com.apple.passwords", "1password", "onepassword", "bitwarden",
        "keepass", "lastpass", "dashlane", "enpass", "nordpass", "protonpass"
    ]

    let maxFrames: Int
    let maxBytes: Int
    private let lock = NSLock()
    private let encodeQueue = DispatchQueue(label: "com.aircue.episodic-archive", qos: .utility)
    private var frames: [ArchivedFrame] = []
    private var totalBytes: Int = 0
    private var nextSeq: Int = 1
    private var generation: UInt64 = 0

    init(maxFrames: Int = defaultMaxFrames, maxBytes: Int = defaultMaxBytes) {
        self.maxFrames = max(1, maxFrames)
        self.maxBytes = max(1, maxBytes)
    }

    var currentGeneration: UInt64 { lock.withLock { generation } }
    var count: Int { lock.withLock { frames.count } }
    var allFrames: [ArchivedFrame] { lock.withLock { frames } }
    var latestFrame: ArchivedFrame? { lock.withLock { frames.last } }
    var estimatedBytes: Int { lock.withLock { totalBytes } }
    var estimatedMemoryBytes: Int { lock.withLock { totalBytes } }

    func reset() {
        lock.withLock {
            frames.removeAll()
            totalBytes = 0
            nextSeq = 1
            generation &+= 1
        }
    }

    static func isProtectedVaultBundle(_ bundle: String) -> Bool {
        guard TurboPrivacyPolicy.isPrivacyEnforced else { return false }
        let lower = bundle.trimmed.lowercased()
        guard !lower.isEmpty else { return false }
        return credentialVaultMarkers.contains { lower.contains($0) }
    }

    @discardableResult
    func append(
        step: Int,
        bundle: String,
        windowTitle: String,
        label: String,
        note: String = "",
        jpegData: Data,
        timestamp: Date = Date(),
        expectedGeneration: UInt64? = nil,
        turnIndex: Int = 0,
        threadID: UUID? = nil
    ) -> ArchivedFrame? {
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !PrivacySurfacePolicy.isEphemeralOnly(
                bundle: bundle,
                windowTitle: windowTitle,
                axSecure: false,
                focusedRole: "",
                limitedSharing: false,
                focusProtected: false,
                checkLiveSecureInput: false
            ) else { return nil }
        }
        let incomingBytes = jpegData.count
        guard incomingBytes <= maxBytes else { return nil }
        return lock.withLock {
            if let expectedGeneration, expectedGeneration != generation {
                return nil
            }
            while !frames.isEmpty && (frames.count >= maxFrames || totalBytes + incomingBytes > maxBytes) {
                let evictIndex: Int
                if let nonFirst = frames.firstIndex(where: { $0.seq != 1 }) {
                    evictIndex = nonFirst
                } else {
                    evictIndex = 0
                }
                let removed = frames.remove(at: evictIndex)
                totalBytes = max(0, totalBytes - removed.jpegData.count)
            }
            let seq = nextSeq
            nextSeq += 1
            let entry = ArchivedFrame(
                seq: seq,
                step: step,
                turnIndex: turnIndex,
                threadID: threadID,
                timestamp: timestamp,
                bundle: bundle.trimmed.redacted,
                windowTitle: String(windowTitle.trimmed.redacted.prefix(120)),
                label: label.trimmed,
                note: String(note.trimmed.redacted.prefix(240)),
                jpegData: jpegData
            )
            frames.append(entry)
            totalBytes += incomingBytes
            return entry
        }
    }

    @discardableResult
    func append(
        step: Int,
        bundle: String,
        windowTitle: String,
        label: String,
        note: String = "",
        image: CGImage,
        timestamp: Date = Date(),
        expectedGeneration: UInt64? = nil,
        turnIndex: Int = 0,
        threadID: UUID? = nil
    ) -> ArchivedFrame? {
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !PrivacySurfacePolicy.isEphemeralOnly(
                bundle: bundle,
                windowTitle: windowTitle,
                axSecure: false,
                focusedRole: "",
                limitedSharing: false,
                focusProtected: false,
                checkLiveSecureInput: true
            ) else { return nil }
        }
        if let expectedGeneration, expectedGeneration != currentGeneration { return nil }
        guard let data = Self.compactJPEG(from: image) else { return nil }
        return append(
            step: step,
            bundle: bundle,
            windowTitle: windowTitle,
            label: label,
            note: note,
            jpegData: data,
            timestamp: timestamp,
            expectedGeneration: expectedGeneration,
            turnIndex: turnIndex,
            threadID: threadID
        )
    }

    @discardableResult
    func append(
        step: Int,
        observation: Observation,
        label: String,
        note: String = "",
        expectedGeneration: UInt64? = nil,
        turnIndex: Int = 0,
        threadID: UUID? = nil
    ) -> ArchivedFrame? {
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !PrivacySurfacePolicy.isEphemeralOnly(frame: observation) else {
                return nil
            }
        }
        return append(
            step: step,
            bundle: observation.bundle,
            windowTitle: observation.ax.windowTitle,
            label: label,
            note: note,
            image: observation.picture.image,
            timestamp: observation.captured,
            expectedGeneration: expectedGeneration,
            turnIndex: turnIndex,
            threadID: threadID
        )
    }

    /// Offloads compact JPEG downscaling/encoding onto a dedicated serial background queue so
    /// `@MainActor` pays 0ms on fast 1-2 step clicks while preserving strict insertion ordering & generation checks.
    func appendAsync(
        step: Int,
        observation: Observation,
        label: String,
        note: String = "",
        expectedGeneration: UInt64? = nil,
        turnIndex: Int = 0,
        threadID: UUID? = nil
    ) {
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !PrivacySurfacePolicy.isEphemeralOnly(frame: observation) else {
                return
            }
        }
        let gen = expectedGeneration ?? currentGeneration
        let cg = observation.picture.image
        let bundle = observation.bundle
        let title = observation.ax.windowTitle
        let ts = observation.captured
        encodeQueue.async { [weak self] in
            guard let self, self.currentGeneration == gen, !TurboPrivacyPolicy.isLiveSecureInputBlocked() else { return }
            guard let data = Self.compactJPEG(from: cg) else { return }
            _ = self.append(
                step: step,
                bundle: bundle,
                windowTitle: title,
                label: label,
                note: note,
                jpegData: data,
                timestamp: ts,
                expectedGeneration: gen,
                turnIndex: turnIndex,
                threadID: threadID
            )
        }
    }

    func recall(
        stepRange: ClosedRange<Int>? = nil,
        lastN: Int? = nil,
        keyword: String? = nil,
        maxImages: Int = 4,
        scope: RecallScope = .session
    ) -> (summary: String, frames: [ArchivedFrame]) {
        recallFrames(stepRange: stepRange, lastN: lastN, keyword: keyword, maxImages: maxImages, scope: scope)
    }

    func recallFrames(
        stepRange: ClosedRange<Int>? = nil,
        lastN: Int? = nil,
        keyword: String? = nil,
        maxImages: Int = 4,
        scope: RecallScope = .session
    ) -> (summary: String, frames: [ArchivedFrame]) {
        let snapshot = lock.withLock { frames }
        var candidates = snapshot
        switch scope {
        case .currentThread(let tid):
            candidates = candidates.filter { $0.threadID == tid }
        case .session:
            break
        }
        if let stepRange {
            candidates = candidates.filter { stepRange.contains($0.step) }
        }
        if let kw = keyword?.trimmed, !kw.isEmpty {
            candidates = candidates.filter { frame in
                frame.windowTitle.localizedCaseInsensitiveContains(kw) ||
                frame.bundle.localizedCaseInsensitiveContains(kw) ||
                frame.label.localizedCaseInsensitiveContains(kw) ||
                frame.note.localizedCaseInsensitiveContains(kw) ||
                "step \(frame.step)".localizedCaseInsensitiveContains(kw)
            }
        }
        if let lastN, lastN > 0 {
            candidates = Array(candidates.suffix(lastN))
        }
        let sampled = Self.sampleEvenly(candidates, maxCount: max(0, maxImages))
        guard !sampled.isEmpty else {
            return ("情景记忆库暂无匹配的历史帧。", [])
        }
        var lines = ["[情景记忆回溯] 匹配 \(candidates.count) 帧，均匀采样返回 \(sampled.count) 帧（按时间顺序）："]
        for (idx, frame) in sampled.enumerated() {
            let notePart = frame.note.isEmpty ? "" : " · \(frame.note)"
            let titlePart = frame.windowTitle.isEmpty ? frame.bundle : frame.windowTitle
            let turnTag = frame.turnIndex > 0 ? ", turn=\(frame.turnIndex)" : ""
            lines.append("\(idx + 1). [seq=\(frame.seq)\(turnTag), step=\(frame.step), \(frame.label)] \(titlePart)\(notePart)")
        }
        return (lines.joined(separator: "\n"), sampled)
    }

    /// Uniform endpoint-inclusive sampling (`_sample_evenly`), always preserving first and last when `maxCount >= 2`.
    static func sampleEvenly<T>(_ items: [T], maxCount: Int) -> [T] {
        guard maxCount > 0, !items.isEmpty else { return [] }
        guard items.count > maxCount else { return items }
        if maxCount == 1 {
            return [items[items.count - 1]]
        }
        let n = items.count
        var indices = [Int]()
        indices.reserveCapacity(maxCount)
        for i in 0..<maxCount {
            let idx = (i * (n - 1)) / (maxCount - 1)
            if indices.last != idx {
                indices.append(idx)
            }
        }
        if indices.last != n - 1 {
            if indices.count == maxCount {
                indices[maxCount - 1] = n - 1
            } else {
                indices.append(n - 1)
            }
        }
        return indices.map { items[$0] }
    }

    static func compactJPEG(from image: CGImage, maxEdge: CGFloat = 768, quality: Double = 0.55) -> Data? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let limit = max(64, maxEdge)
        let longest = CGFloat(max(w, h))
        let targetImage: CGImage
        if longest > limit {
            let scale = limit / longest
            let tw = max(1, Int((CGFloat(w) * scale).rounded()))
            let th = max(1, Int((CGFloat(h) * scale).rounded()))
            guard let scaled = WindowFrames.scaleCGImageFast(
                image,
                toWidth: tw,
                height: th,
                fallbackInterpolation: .medium
            ) else { return nil }
            targetImage = scaled
        } else {
            targetImage = image
        }
        let out = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let clampedQuality = max(0.1, min(1.0, quality))
        CGImageDestinationAddImage(writer, targetImage, [kCGImageDestinationLossyCompressionQuality: clampedQuality] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { return nil }
        return out as Data
    }
}

// MARK: - Post-Burst Reflection & Policy

struct PostBurstReflection: Equatable, Sendable {
    let taskCompleted: Bool
    let shouldContinue: Bool
    let progressMade: Bool
    let goalProgressPct: Int
    let verifiedEvidence: String
    let missingOrDefect: String
    let nextActionPlan: String
    let preferShortcuts: Bool
    let needMoreSteps: Bool
    let shellCommand: String?
    let recallRange: ClosedRange<Int>?
    let recallLastN: Int?
    let recallKeyword: String?
    let outcomes: [String]?
    let proofs: [String]?
    let goalReport: GoalReport?

    init(
        taskCompleted: Bool,
        shouldContinue: Bool,
        progressMade: Bool,
        goalProgressPct: Int,
        verifiedEvidence: String,
        missingOrDefect: String,
        nextActionPlan: String,
        preferShortcuts: Bool,
        needMoreSteps: Bool,
        shellCommand: String?,
        recallRange: ClosedRange<Int>?,
        recallLastN: Int?,
        recallKeyword: String?,
        outcomes: [String]? = nil,
        proofs: [String]? = nil,
        goalReport: GoalReport? = nil
    ) {
        self.taskCompleted = taskCompleted
        self.shouldContinue = shouldContinue
        self.progressMade = progressMade
        self.goalProgressPct = goalProgressPct
        self.verifiedEvidence = verifiedEvidence
        self.missingOrDefect = missingOrDefect
        self.nextActionPlan = nextActionPlan
        self.preferShortcuts = preferShortcuts
        self.needMoreSteps = needMoreSteps
        self.shellCommand = shellCommand
        self.recallRange = recallRange
        self.recallLastN = recallLastN
        self.recallKeyword = recallKeyword
        self.outcomes = outcomes
        self.proofs = proofs
        self.goalReport = goalReport
    }

    private static let reflectionMarkerKeys: Set<String> = [
        "taskCompleted", "task_completed",
        "shouldContinue", "should_continue",
        "progressMade", "progress_made",
        "goalProgressPct", "goal_progress_pct",
        "verifiedEvidence", "verified_evidence",
        "missingOrDefect", "missing_or_defect",
        "nextActionPlan", "next_action_plan",
        "preferShortcuts", "prefer_shortcuts",
        "needMoreSteps", "need_more_steps",
        "shellCommand", "shell_command",
        "recallRange", "recall_range",
        "recallLastN", "recall_last_n",
        "recallKeyword", "recall_keyword"
    ]

    static func parse(_ raw: String) -> PostBurstReflection? {
        guard let obj = DirectorJSONExtractor.extractJSONObject(raw) else { return nil }
        guard obj.keys.contains(where: { reflectionMarkerKeys.contains($0) }) else { return nil }

        let taskCompleted = boolValue(obj["taskCompleted"] ?? obj["task_completed"] ?? obj["completed"] ?? obj["done"]) ?? false
        let shouldContinue = boolValue(obj["shouldContinue"] ?? obj["should_continue"] ?? obj["continue"]) ?? !taskCompleted
        let progressMade = boolValue(obj["progressMade"] ?? obj["progress_made"]) ?? false
        let rawPct = intValue(obj["goalProgressPct"] ?? obj["goal_progress_pct"] ?? obj["progress_pct"])
            ?? (taskCompleted ? 100 : 0)
        let goalProgressPct = max(0, min(100, rawPct))

        let verifiedEvidence = stringValue(obj["verifiedEvidence"] ?? obj["verified_evidence"] ?? obj["evidence"])?.redacted ?? ""
        let missingOrDefect = stringValue(obj["missingOrDefect"] ?? obj["missing_or_defect"] ?? obj["missing"] ?? obj["defect"])?.redacted ?? ""
        let nextActionPlan = stringValue(obj["nextActionPlan"] ?? obj["next_action_plan"] ?? obj["next_plan"] ?? obj["plan"])?.redacted ?? ""
        let preferShortcuts = boolValue(obj["preferShortcuts"] ?? obj["prefer_shortcuts"]) ?? false
        let needMoreSteps = boolValue(obj["needMoreSteps"] ?? obj["need_more_steps"]) ?? false

        let rawShell = stringValue(obj["shellCommand"] ?? obj["shell_command"])
        let shellCommand: String? = rawShell.flatMap { cmd in
            let clean = cmd.trimmed
            guard !clean.isEmpty, clean == clean.redacted else { return nil }
            return clean
        }

        let recallRange = parseRange(obj["recallRange"] ?? obj["recall_range"])
        let recallLastN = intValue(obj["recallLastN"] ?? obj["recall_last_n"]).flatMap { $0 > 0 ? $0 : nil }
        let recallKeyword = stringValue(obj["recallKeyword"] ?? obj["recall_keyword"]).flatMap { kw in
            let clean = kw.trimmed.redacted
            return clean.isEmpty ? nil : clean
        }

        let report: GoalReport? = {
            if let direct = GoalReport.read(raw) { return direct }
            if let data = try? JSONSerialization.data(withJSONObject: obj),
               let encoded = String(data: data, encoding: .utf8) {
                return GoalReport.read(encoded)
            }
            return nil
        }()

        return PostBurstReflection(
            taskCompleted: taskCompleted,
            shouldContinue: shouldContinue,
            progressMade: progressMade,
            goalProgressPct: goalProgressPct,
            verifiedEvidence: verifiedEvidence,
            missingOrDefect: missingOrDefect,
            nextActionPlan: nextActionPlan,
            preferShortcuts: preferShortcuts,
            needMoreSteps: needMoreSteps,
            shellCommand: shellCommand,
            recallRange: recallRange,
            recallLastN: recallLastN,
            recallKeyword: recallKeyword,
            outcomes: report?.outcomes,
            proofs: report?.proofs,
            goalReport: report
        )
    }

    private static func boolValue(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool { return b }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return num.boolValue }
            return num.intValue != 0
        }
        if let s = (raw as? String)?.trimmed.lowercased() {
            if ["true", "1", "yes"].contains(s) { return true }
            if ["false", "0", "no"].contains(s) { return false }
        }
        return nil
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            let d = num.doubleValue
            return d.isFinite ? Int(d.rounded()) : nil
        }
        if let s = (raw as? String)?.trimmed, let d = Double(s), d.isFinite {
            return Int(d.rounded())
        }
        return nil
    }

    private static func stringValue(_ raw: Any?) -> String? {
        guard let s = raw as? String else { return nil }
        let trimmed = s.trimmed
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func parseRange(_ raw: Any?) -> ClosedRange<Int>? {
        guard let raw else { return nil }
        if let arr = raw as? [Any], arr.count >= 2,
           let a = intValue(arr[0]), let b = intValue(arr[1]) {
            return min(a, b)...max(a, b)
        }
        if let dict = raw as? [String: Any] {
            let a = intValue(dict["start"] ?? dict["from"] ?? dict["min"] ?? dict["lowerBound"])
            let b = intValue(dict["end"] ?? dict["to"] ?? dict["max"] ?? dict["upperBound"])
            if let a, let b {
                return min(a, b)...max(a, b)
            }
        }
        if let s = (raw as? String)?.trimmed, !s.isEmpty {
            let cleaned = s
                .replacingOccurrences(of: "...", with: "-")
                .replacingOccurrences(of: "..", with: "-")
                .replacingOccurrences(of: "~", with: "-")
            let parts = cleaned.split(separator: "-").map { String($0).trimmed }
            if parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]) {
                return min(a, b)...max(a, b)
            }
        }
        return nil
    }

    static func buildPrompt(
        goal: String,
        step: Int,
        stepBudget: Int,
        inAppEffects: Int,
        appName: String,
        windowTitle: String,
        reason: String,
        doneClaim: String? = nil,
        checklistContext: String,
        recentHistory: [String]
    ) -> String {
        let recentLines = recentHistory.suffix(8).joined(separator: "\n")
        let claimNote = doneClaim.map { "快脑刚声明已完成：「\(String($0.redacted.compact.prefix(240)))」" } ?? "当前阶段触发原因：\(reason)"
        return """
        总目标：\(goal)
        当前进度：第 \(step)/\(stepBudget) 步（硬上限 \(DynamicStepBudget.hardCeiling) 步），应用内已生效操作 \(inAppEffects) 次，当前应用「\(appName) / \(windowTitle)」。
        \(claimNote)
        \(checklistContext)
        最近执行摘要：
        \(recentLines)
        请严格对照当前最新画面与总目标进行低思考质检：判断是否真正完整达成目标；若未完成、遗漏细节或陷入循环，给出精确可执行的下一步计划（可使用快捷键、平滑轨迹 stroke，或需探测/处理/核验媒体文件时提供 shell_command；如需回看更早步骤画面可填写 recall_range / recall_last_n / recall_keyword）。
        """
    }
}

enum PostBurstPolicy {
    static let maxDoneAudits = 1
    static let maxBurstSteps = 10
    static let ineffectiveTrigger = 2

    static func shouldReflectOnDone(
        isComplexTask: Bool,
        step: Int,
        inAppEffects: Int,
        disputedContinuation: Bool,
        doneAudits: Int,
        hasUnresolvedChecklist: Bool = false
    ) -> Bool {
        _ = step
        _ = inAppEffects
        guard doneAudits < maxDoneAudits else { return false }
        return isComplexTask || disputedContinuation || hasUnresolvedChecklist
    }

    static func shouldReflectMidTask(
        cycleLength: Int = 0,
        ineffective: Int = 0,
        burstSteps: Int = 0,
        lastShellExitCode: Int32? = nil
    ) -> Bool {
        _ = burstSteps
        _ = lastShellExitCode
        if cycleLength > 0 { return true }
        if ineffective >= ineffectiveTrigger { return true }
        return false
    }

    /// Healthy advancing runs expand `DynamicStepBudget` deterministically at 0ms without blocking
    /// on a serial remote reflection round-trip. Unresolved checklist items or transient visual drift
    /// must NOT block expansion when the burst made verified progress with zero cycle detected.
    static func shouldExpandBudgetLocally(
        verifiedProgressInBurst: Bool,
        ineffective: Int,
        cycleLength: Int,
        driftNeedsRefocus: Bool,
        hasUnresolvedChecklist: Bool
    ) -> Bool {
        _ = driftNeedsRefocus
        _ = hasUnresolvedChecklist
        return verifiedProgressInBurst &&
            ineffective == 0 &&
            cycleLength == 0
    }

    static func vetoHistoryNote(
        doneAudits: Int,
        defectText: String,
        nextActionPlan: String,
        shellCommand: String?
    ) -> String {
        var note = "【阶段质检否决提前完成（第 \(doneAudits)/\(maxDoneAudits) 次）】"
        let cleanDefect = defectText.trimmed
        if !cleanDefect.isEmpty { note += "缺失/问题：\(cleanDefect)。" }
        let cleanPlan = nextActionPlan.trimmed
        if !cleanPlan.isEmpty { note += "建议推进：\(cleanPlan)。" }
        if let shellCmd = shellCommand?.trimmed, !shellCmd.isEmpty {
            note += "可直接调用 shell 执行核验/处理：`\(shellCmd)`。"
        }
        return note
    }
}

// MARK: - Dynamic Step Budget (14/20 -> +12 -> 48; ultraFast: 32 -> +12 -> 64)

struct DynamicStepBudget: Equatable, Sendable {
    static let standardHardCeiling = 48
    static let ultraFastHardCeiling = 64
    static var hardCeiling: Int {
        SpeedProfile.current == .ultraFast ? ultraFastHardCeiling : standardHardCeiling
    }
    static let increment = 12
    static let remainingThresholdToExpand = 2

    let baseBudget: Int
    private(set) var currentBudget: Int
    private(set) var expansionsCount: Int = 0
    private let ceiling: Int

    init(configuredMaxSteps: Int, isComplexTask: Bool) {
        let isUltraFast = SpeedProfile.current == .ultraFast
        let resolvedCeiling = isUltraFast ? Self.ultraFastHardCeiling : Self.standardHardCeiling
        let floor = isUltraFast ? 32 : (isComplexTask ? 20 : 14)
        let initial = min(resolvedCeiling, max(configuredMaxSteps, floor))
        self.ceiling = resolvedCeiling
        self.baseBudget = initial
        self.currentBudget = initial
    }

    var remainingCeiling: Int {
        max(0, ceiling - currentBudget)
    }

    func remainingSteps(at currentStep: Int) -> Int {
        max(0, currentBudget - currentStep)
    }

    @discardableResult
    mutating func tryExpand(
        currentStep: Int,
        verifiedProgressInBurst: Bool,
        cycleDetected: Bool,
        reflectorApproved: Bool
    ) -> Bool {
        let remaining = currentBudget - currentStep
        guard remaining <= Self.remainingThresholdToExpand,
              verifiedProgressInBurst,
              !cycleDetected,
              reflectorApproved,
              currentBudget < ceiling else {
            return false
        }
        let next = min(ceiling, currentBudget + Self.increment)
        guard next > currentBudget else { return false }
        currentBudget = next
        expansionsCount += 1
        return true
    }
}

// MARK: - Zero-JPEG Thinking-Phase Luma Drift Monitor

final class ThinkingDriftMonitor: @unchecked Sendable {
    static let defaultThreshold: Double = 0.025
    static let defaultMaxFrames: Int = 4
    static let topMenuBarMaskFraction: Double = 0.04

    struct DriftFrame: @unchecked Sendable {
        let seq: Int
        let timestamp: Date
        let luma: [UInt8]
        let driftFromBaseline: Double
        let image: CGImage?
    }

    struct Summary: Equatable, Sendable {
        let maxDrift: Double
        let needsRefocus: Bool
        let retainedCount: Int
        let exceededCount: Int
        let threshold: Double
    }

    let threshold: Double
    let maxFrames: Int
    let sampleWidth: Int
    let sampleHeight: Int

    private let lock = NSLock()
    private var baselineLuma: [UInt8]?
    private var retained: [DriftFrame] = []
    private var _maxDrift: Double = 0
    private var _exceededCount: Int = 0
    private var _sampleSeq: Int = 0

    init(
        threshold: Double = defaultThreshold,
        maxFrames: Int = defaultMaxFrames,
        width: Int = 320,
        height: Int = 200
    ) {
        self.threshold = max(0.0, threshold)
        self.maxFrames = max(1, maxFrames)
        self.sampleWidth = max(16, width)
        self.sampleHeight = max(25, height)
    }

    var maxDrift: Double { lock.withLock { _maxDrift } }
    var needsRefocus: Bool { lock.withLock { _maxDrift > threshold } }
    var retainedFrames: [DriftFrame] { lock.withLock { retained } }
    var summary: Summary {
        lock.withLock {
            Summary(
                maxDrift: _maxDrift,
                needsRefocus: _maxDrift > threshold,
                retainedCount: retained.count,
                exceededCount: _exceededCount,
                threshold: threshold
            )
        }
    }

    func reset(baselineLuma: [UInt8]? = nil) {
        lock.withLock {
            self.baselineLuma = baselineLuma
            self.retained.removeAll()
            self._maxDrift = 0
            self._exceededCount = 0
            self._sampleSeq = 0
        }
    }

    func reset(baselineImage: CGImage?) {
        let luma = baselineImage.flatMap { try? Picture.luma($0, width: sampleWidth, height: sampleHeight) }
        reset(baselineLuma: luma)
    }

    func setBaseline(luma: [UInt8]) {
        lock.withLock {
            self.baselineLuma = luma
        }
    }

    func setBaseline(image: CGImage) {
        guard let luma = try? Picture.luma(image, width: sampleWidth, height: sampleHeight) else { return }
        setBaseline(luma: luma)
    }

    @discardableResult
    func record(image: CGImage, timestamp: Date = Date()) -> Double {
        guard let luma = try? Picture.luma(image, width: sampleWidth, height: sampleHeight) else { return 0 }
        return record(luma: luma, timestamp: timestamp, image: image)
    }

    @discardableResult
    func record(luma: [UInt8], timestamp: Date = Date(), image: CGImage? = nil) -> Double {
        lock.withLock {
            _sampleSeq += 1
            let seq = _sampleSeq
            guard let base = baselineLuma else {
                baselineLuma = luma
                return 0
            }
            let drift = Self.lumaDrift(
                base,
                luma,
                width: sampleWidth,
                height: sampleHeight,
                maskTopFraction: Self.topMenuBarMaskFraction
            )
            if drift > _maxDrift {
                _maxDrift = drift
            }
            if drift > threshold {
                _exceededCount += 1
                let frame = DriftFrame(
                    seq: seq,
                    timestamp: timestamp,
                    luma: luma,
                    driftFromBaseline: drift,
                    image: image
                )
                retained.append(frame)
                if retained.count > maxFrames {
                    if maxFrames <= 1 {
                        retained = [retained[retained.count - 1]]
                    } else {
                        let first = retained[0]
                        let tailCount = maxFrames - 1
                        retained = [first] + Array(retained.suffix(tailCount))
                    }
                }
            }
            return drift
        }
    }

    /// Computes pixel luma change ratio while masking out the top menu bar rows (default 4% of height).
    static func lumaDrift(
        _ a: [UInt8],
        _ b: [UInt8],
        width: Int = 320,
        height: Int = 200,
        maskTopFraction: Double = topMenuBarMaskFraction
    ) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1.0 }
        let startOffset: Int
        if a.count == width * height && height > 1 {
            let skipRows = min(height - 1, max(0, Int((Double(height) * maskTopFraction).rounded())))
            startOffset = skipRows * width
        } else {
            let skipElems = min(a.count - 1, max(0, Int((Double(a.count) * maskTopFraction).rounded())))
            startOffset = skipElems
        }
        let bodyLen = a.count - startOffset
        guard bodyLen > 0 else { return 0 }
        return a.withUnsafeBufferPointer { bufA in
            b.withUnsafeBufferPointer { bufB in
                guard let ptrA = bufA.baseAddress?.advanced(by: startOffset),
                      let ptrB = bufB.baseAddress?.advanced(by: startOffset) else { return 1.0 }
                return cpt_delta(ptrA, ptrB, bodyLen)
            }
        }
    }
}
