import Foundation
import os

public enum ClaudeSessionError: Error, LocalizedError, Equatable {
    /// The configuration provider returned nil (the CLI isn't installed or can't be found).
    case cliNotFound
    case launchFailed(String)
    case notRunning
    /// The conversation was held with an account that isn't, or may not be, the current one: nothing was sent.
    case accountChanged

    public var errorDescription: String? {
        switch self {
        case .accountChanged:
            return ConnectionIdentity.changedMessage
        case .cliNotFound:
            return L10n.tr("claude.error.cli_not_found")
        case let .launchFailed(reason):
            return L10n.format("claude.error.launch_failed", reason)
        case .notRunning:
            return L10n.tr("claude.error.not_running")
        }
    }
}

private let claudeLog = Logger(subsystem: "app.hyperglide", category: "claude")

/// Writing to a pipe whose reader died must fail with EPIPE instead of killing Glide.
private let claudeIgnoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

/// The model backend: a long-lived `claude -p --input-format stream-json` process, plus (optionally)
/// a pre-warmed standby process so that starting a new conversation costs no CLI startup time.
///
/// All public API is main-actor only. Stdout is read and decoded on a background thread; events are
/// delivered to `eventHandler` on the main actor, in order. Writes happen on a per-process serial
/// queue, so sending a large screenshot never blocks the main thread.
@MainActor
public final class ClaudeSession: ClaudeSessioning {
    public var eventHandler: ((ClaudeEvent) -> Void)?
    public var terminationHandler: ((String?) -> Void)?

    public var isRunning: Bool { active?.isRunning ?? false }

    private let configProvider: @MainActor () -> ClaudeLaunchConfig?
    /// Whom Claude Code is signed in as now. Each process keeps what it was when it was launched.
    private let readAccount: @MainActor () -> ClaudeAccountMark
    /// Clock used for `rate_limit_event` reset-date bounds and expiry (injectable for tests).
    private let now: @MainActor () -> Date
    private let prewarmStandby: Bool
    private let standbyDelayAfterInit: Duration
    private let standbyDelayAfterPromotion: Duration

    private var active: ClaudeChildProcess?
    private var standby: ClaudeChildProcess?
    private var standbyLaunchTask: Task<Void, Never>?
    private var nextProcessID: UInt64 = 0
    /// Active processes that died and were replaced by `start()` before their exit was delivered.
    private var unreportedExits: Set<UInt64> = []

    /// - Parameters:
    ///   - configProvider: Called whenever a process must be launched; nil means the CLI wasn't found.
    ///   - prewarmStandby: Keep a spare process running so `restart` is instant.
    public convenience init(configProvider: @escaping @MainActor () -> ClaudeLaunchConfig?, prewarmStandby: Bool = true) {
        let account = ClaudeAccountReader()
        self.init(configProvider: configProvider, readAccount: { account.read() }, prewarmStandby: prewarmStandby,
                  standbyDelayAfterInit: .seconds(2), standbyDelayAfterPromotion: .milliseconds(1500))
    }

    /// Designated initializer with adjustable standby timing (tests use short delays), replaceable account and clock.
    init(configProvider: @escaping @MainActor () -> ClaudeLaunchConfig?,
         readAccount: @escaping @MainActor () -> ClaudeAccountMark, prewarmStandby: Bool,
         standbyDelayAfterInit: Duration, standbyDelayAfterPromotion: Duration,
         now: @escaping @MainActor () -> Date = { Date() }) {
        _ = claudeIgnoreSIGPIPE
        self.configProvider = configProvider
        self.readAccount = readAccount
        self.now = now
        self.prewarmStandby = prewarmStandby
        self.standbyDelayAfterInit = standbyDelayAfterInit
        self.standbyDelayAfterPromotion = standbyDelayAfterPromotion
    }

    // MARK: ClaudeSessioning

    public func start() throws {
        if let active {
            if active.isRunning { return }
            // It died; its exit notification may still be in flight. Report it when it lands.
            unreportedExits.insert(active.id)
            self.active = nil
        }
        guard let config = configProvider() else { throw ClaudeSessionError.cliNotFound }
        try activate(config: config)
    }

    public func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
        // Before `start()`: a process that died must not be replaced by one of another account for this message.
        guard !accountMayHaveChanged else { throw ClaudeSessionError.accountChanged }
        // Nor by any other: the conversation died with it. Its exit is reported on its own.
        if let active, active.hasMessages, !active.isRunning { throw ClaudeSessionError.notRunning }
        try start()
        guard let active else { throw ClaudeSessionError.notRunning }
        active.hasMessages = true
        // Base64 + JSON encoding of a screenshot takes milliseconds: do it on the writer queue.
        active.write { ClaudeStreamEncoder.userMessage(text: text, imageJPEG: imageJPEG, priority: priority) }
    }

    public func interrupt() {
        guard let active, active.isRunning else { return }
        let requestID = "glide-interrupt-\(UUID().uuidString)"
        active.write { ClaudeStreamEncoder.interrupt(requestID: requestID) }
    }

    public func restart(config: ClaudeLaunchConfig?) throws {
        guard let wanted = config ?? configProvider() else { throw ClaudeSessionError.cliNotFound }
        let old = active
        active = nil
        // Retire the old process only after its replacement is up, so the swap is as quick as possible.
        defer { old?.terminate() }
        try activate(config: wanted)
    }

    public func shutdown() {
        standbyLaunchTask?.cancel()
        standbyLaunchTask = nil
        unreportedExits.removeAll()
        let processes = [active, standby]
        active = nil
        standby = nil
        for process in processes { process?.terminate() }
    }

    /// The process reads Claude Code's sign-in again by itself, so a conversation can end up with another account.
    public var accountHasChanged: Bool { active.map { $0.account != readAccount() } ?? false }

    /// Also true once something was sent while no account is known.
    public var accountMayHaveChanged: Bool {
        guard let active else { return false }
        let now = readAccount()
        return now != active.account || (now == .unknown && active.hasMessages)
    }

    // MARK: Test hooks

    /// Process id of the active / standby child (nil when there is none).
    var activePID: Int32? { active?.pid }
    var standbyPID: Int32? { standby?.pid }
    /// True once the standby process reported `system/init`.
    var standbyIsInitialized: Bool { standby?.initInfo != nil }

    // MARK: Process management

    /// Makes a process running `config` the active one: promotes a matching standby (instant) or launches anew. A
    /// standby launched under another account, or one nobody can tell, is never promoted.
    private func activate(config: ClaudeLaunchConfig) throws {
        standbyLaunchTask?.cancel()
        standbyLaunchTask = nil
        if let spare = standby, spare.isRunning, spare.config == config,
           spare.account != .unknown, spare.account == readAccount() {
            standby = nil
            active = spare
            claudeLog.info("Promoted standby claude (pid \(spare.pid, privacy: .public))")
            if let info = spare.initInfo {
                // Its init was swallowed while it was a standby. Re-emit asynchronously (not from inside
                // this call) and only if it is still the active process by then.
                let id = spare.id
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.active?.id == id else { return }
                        self.eventHandler?(.initialized(sessionID: info.sessionID, model: info.model))
                    }
                }
            }
            // Don't let the next spare compete with the first turn of the promoted one.
            scheduleStandby(after: standbyDelayAfterPromotion)
        } else {
            standby?.terminate()
            standby = nil
            active = try launch(config: config)
            // The next standby is scheduled once this process reports `system/init`.
        }
    }

    private func launch(config: ClaudeLaunchConfig) throws -> ClaudeChildProcess {
        nextProcessID += 1
        let id = nextProcessID
        // The account is read before the launch: a sign-in while the process starts counts as a change.
        let child = try ClaudeChildProcess.launch(
            id: id, config: config, account: readAccount(),
            onLines: { [weak self] lines in self?.receive(lines, fromProcess: id) },
            onExit: { [weak self] status, stderrTail in
                self?.processExited(id: id, status: status, stderrTail: stderrTail)
            }
        )
        claudeLog.info("Launched claude (pid \(child.pid, privacy: .public), model \(config.model, privacy: .public))")
        return child
    }

    private func scheduleStandby(after delay: Duration) {
        guard prewarmStandby else { return }
        standbyLaunchTask?.cancel()
        standbyLaunchTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.launchStandbyIfNeeded()
        }
    }

    private func launchStandbyIfNeeded() {
        standbyLaunchTask = nil
        guard prewarmStandby, standby == nil, let active, active.isRunning else { return }
        guard readAccount() != .unknown else { return } // It could never be promoted.
        do {
            standby = try launch(config: active.config)
        } catch {
            claudeLog.error("Couldn't launch a standby claude: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func receive(_ lines: [ClaudeDecodedLine], fromProcess id: UInt64) {
        for decoded in lines {
            var event = decoded.event
            if let active, active.id == id {
                switch event {
                case let .initialized(sessionID, model):
                    active.initInfo = ClaudeInitInfo(sessionID: sessionID, model: model)
                    if standby == nil, standbyLaunchTask == nil {
                        scheduleStandby(after: standbyDelayAfterInit)
                    }
                case let .rateLimit(info):
                    // The account is read only where it matters: this runs for every streamed piece of a reply.
                    if readAccount() == active.account {
                        // Treat past or >8-day timestamps at receipt as unreliable (nil) so a real limit
                        // still falls back to 1h instead of being dropped or locking out for weeks.
                        let currentTime = now()
                        let trusted = PlanLimitReset.trustedDate(info.resetsAt, now: currentTime)
                        active.rateLimit = ClaudeRateLimitInfo(status: info.status, resetsAt: trusted,
                                                               rateLimitType: info.rateLimitType)
                        active.rateLimitExpiresAt = PlanLimitReset.effectiveDate(trusted, now: currentTime)
                    } else {
                        active.rateLimit = nil
                    }
                case .assistant:
                    if let code = decoded.assistantErrorCode { active.turnAssistantErrorCode = code }
                    if let status = decoded.assistantAPIErrorStatus { active.turnAssistantAPIErrorStatus = status }
                case var .result(result):
                    let assistantCode = active.turnAssistantErrorCode
                    let assistantStatus = active.turnAssistantAPIErrorStatus
                    active.turnAssistantErrorCode = nil
                    active.turnAssistantAPIErrorStatus = nil
                    if result.errorCode == nil { result.errorCode = assistantCode }
                    if result.apiErrorStatus == nil { result.apiErrorStatus = assistantStatus }
                    if readAccount() != active.account { active.rateLimit = nil }
                    result.errorKind = Self.classifyTurnResult(result, process: active, now: now())
                    event = .result(result)
                default:
                    break
                }
                // The handler may restart or shut down the session; re-checked for every event.
                eventHandler?(event)
            } else if let standby, standby.id == id {
                // A standby's output is never forwarded; just note that it is ready.
                if case let .initialized(sessionID, model) = event {
                    standby.initInfo = ClaudeInitInfo(sessionID: sessionID, model: model)
                    claudeLog.debug("Standby claude (pid \(standby.pid, privacy: .public)) is ready")
                }
            } else {
                return // A retired process.
            }
        }
    }

    /// Combines the process's remembered `rate_limit_event` state with the turn's structured outcome.
    /// Never reads `result.text`. A rejected state stays active across repeated limit failures until
    /// replaced by another event, cleared by a successful reply, expired (at `resetsAt`, or an hour after an
    /// event without a reliable date), invalidated by an account change, or discarded when the process ends.
    private static func classifyTurnResult(_ result: TurnResult, process: ClaudeChildProcess, now: Date) -> TurnErrorKind? {
        let isInterrupted = result.terminalReason == "interrupted" || result.subtype == "interrupted"
        if !result.isError && !isInterrupted {
            process.rateLimit = nil
            return nil
        }
        guard let limit = process.rateLimit else { return nil }
        if now >= process.rateLimitExpiresAt {
            process.rateLimit = nil
            return nil
        }
        guard limit.isRejected, !isInterrupted, result.subtype != "error_max_turns" else { return nil }
        let code = result.errorCode?.lowercased()
        let isLimitFailure = code == "rate_limit" || code == "rate_limit_error" || result.apiErrorStatus == 429
        guard isLimitFailure else { return nil }
        return .planLimit(resetsAt: limit.resetsAt)
    }

    private func processExited(id: UInt64, status: Int32, stderrTail: String?) {
        if let active, active.id == id {
            self.active = nil
            claudeLog.error("claude (pid \(active.pid, privacy: .public)) exited unexpectedly, status \(status, privacy: .public)")
            terminationHandler?(stderrTail)
        } else if unreportedExits.remove(id) != nil {
            claudeLog.error("claude exited unexpectedly, status \(status, privacy: .public)")
            terminationHandler?(stderrTail)
        } else if let standby, standby.id == id {
            self.standby = nil
            claudeLog.error("Standby claude (pid \(standby.pid, privacy: .public)) exited, status \(status, privacy: .public)")
        }
    }
}

// MARK: - Child process

private struct ClaudeInitInfo: Sendable {
    var sessionID: String
    var model: String
}

/// One `claude` child process: its pipes, a stdout reader thread that decodes events, a stderr
/// reader that keeps the last lines, and a serial writer for stdin.
private final class ClaudeChildProcess: @unchecked Sendable {
    let id: UInt64
    let config: ClaudeLaunchConfig
    /// Whom Claude Code was signed in as just before the launch.
    let account: ClaudeAccountMark
    private let process: Process
    private let stdin: FileHandle
    private let writeQueue: DispatchQueue
    /// Only touched on `writeQueue` (or in `deinit`, when nothing else can).
    private var stdinClosed = false

    /// Set once the process reported `system/init`.
    @MainActor var initInfo: ClaudeInitInfo?
    /// A message was sent to it.
    @MainActor var hasMessages = false
    /// Last `rate_limit_event` seen on this process (cleared on success, expiry, account change or exit).
    @MainActor var rateLimit: ClaudeRateLimitInfo?
    /// Until when `rateLimit` counts, also without a reliable date: a stale one would turn an ordinary 429 into a limit.
    @MainActor var rateLimitExpiresAt = Date.distantPast
    /// Sideband structured error metadata from the current turn's `assistant` message.
    @MainActor var turnAssistantErrorCode: String?
    @MainActor var turnAssistantAPIErrorStatus: Int?

    var isRunning: Bool { process.isRunning }
    var pid: Int32 { process.processIdentifier }

    private init(id: UInt64, config: ClaudeLaunchConfig, account: ClaudeAccountMark, process: Process, stdin: FileHandle) {
        self.id = id
        self.config = config
        self.account = account
        self.process = process
        self.stdin = stdin
        self.writeQueue = DispatchQueue(label: "app.hyperglide.claude.stdin.\(id)", qos: .userInteractive)
    }

    deinit {
        // Closing stdin makes the CLI exit by itself (e.g. if the session was released without shutdown()).
        if !stdinClosed { try? stdin.close() }
    }

    static func launch(id: UInt64, config: ClaudeLaunchConfig, account: ClaudeAccountMark,
                       onLines: @escaping @MainActor @Sendable ([ClaudeDecodedLine]) -> Void,
                       onExit: @escaping @MainActor @Sendable (Int32, String?) -> Void) throws -> ClaudeChildProcess {
        guard ClaudeCLI.isExecutableFile(config.executablePath) else {
            throw ClaudeSessionError.launchFailed("\(config.executablePath) is not an executable file")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: config.executablePath)
        process.arguments = config.arguments()
        process.currentDirectoryURL = URL(fileURLWithPath: config.workingDirectory, isDirectory: true)
        process.environment = ClaudeLaunchConfig.sanitizedEnvironment(ProcessInfo.processInfo.environment)
        process.qualityOfService = .userInteractive
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let child = ClaudeChildProcess(id: id, config: config, account: account, process: process, stdin: stdinPipe.fileHandleForWriting)
        let stdoutDone = DispatchSemaphore(value: 0)
        let stderrDone = DispatchSemaphore(value: 0)
        let stderrTail = ClaudeStderrTail(capacity: 40)

        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            // Report the exit only after the readers delivered everything the process wrote.
            DispatchQueue.global(qos: .utility).async {
                _ = stdoutDone.wait(timeout: .now() + 2)
                _ = stderrDone.wait(timeout: .now() + 0.5)
                let tail = stderrTail.text
                DispatchQueue.main.async { MainActor.assumeIsolated { onExit(status, tail) } }
            }
        }

        do {
            try process.run()
        } catch {
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            throw ClaudeSessionError.launchFailed(error.localizedDescription)
        }

        child.startStdoutReader(stdoutPipe.fileHandleForReading, onLines: onLines, done: stdoutDone)
        Self.startStderrReader(stderrPipe.fileHandleForReading, tail: stderrTail, done: stderrDone, id: id)
        return child
    }

    /// Queues a line for stdin. `makeLine` runs on the writer queue (so heavy encoding stays off the
    /// main thread); lines are written in the order they were queued.
    func write(_ makeLine: @escaping @Sendable () -> String) {
        writeQueue.async { [self] in
            guard !stdinClosed else { return }
            do {
                try stdin.write(contentsOf: Data(makeLine().utf8))
            } catch {
                // The process is gone or going; its exit is reported separately.
                claudeLog.error("Writing to claude (pid \(self.pid, privacy: .public)) failed: \(error.localizedDescription, privacy: .public)")
                closeStdin()
            }
        }
    }

    /// Ends the process: stdin EOF (after queued writes), SIGTERM now, SIGKILL after 1 s if still alive.
    func terminate() {
        writeQueue.async { [self] in closeStdin() }
        guard process.isRunning else { return }
        process.terminate()
        let process = self.process
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    private func closeStdin() {
        guard !stdinClosed else { return }
        stdinClosed = true
        try? stdin.close()
    }

    private func startStdoutReader(_ handle: FileHandle, onLines: @escaping @MainActor @Sendable ([ClaudeDecodedLine]) -> Void,
                                   done: DispatchSemaphore) {
        // Holds the child weakly: a reader must not keep stdin open (and the CLI alive) on its own.
        let thread = Thread { [weak self] in
            var splitter = ClaudeLineSplitter()
            func deliver(_ lines: [String]) {
                var decodedLines: [ClaudeDecodedLine] = []
                decodedLines.reserveCapacity(lines.count)
                for line in lines {
                    guard let decoded = ClaudeStreamDecoder.decodeLine(line) else { continue }
                    if case let .controlRequest(requestID, subtype) = decoded.event {
                        // We run without tools, so nothing should ask; decline at once so the CLI never waits.
                        self?.write {
                            ClaudeStreamEncoder.controlError(requestID: requestID,
                                                             message: "Hyperglide doesn't support \(subtype.isEmpty ? "this request" : subtype)")
                        }
                    }
                    decodedLines.append(decoded)
                }
                guard !decodedLines.isEmpty else { return }
                let batch = decodedLines
                DispatchQueue.main.async { MainActor.assumeIsolated { onLines(batch) } }
            }
            ClaudePipeReading.readUntilEOF(handle) { chunk in
                deliver(splitter.append(chunk))
            }
            if let last = splitter.finish() { deliver([last]) }
            try? handle.close()
            done.signal()
        }
        thread.name = "app.hyperglide.claude.stdout.\(id)"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private static func startStderrReader(_ handle: FileHandle, tail: ClaudeStderrTail, done: DispatchSemaphore, id: UInt64) {
        let thread = Thread {
            ClaudePipeReading.readUntilEOF(handle, bufferSize: 16 * 1024) { tail.append($0) }
            try? handle.close()
            done.signal()
        }
        thread.name = "app.hyperglide.claude.stderr.\(id)"
        thread.qualityOfService = .utility
        thread.start()
    }
}

/// The last N lines a process wrote to stderr (thread-safe).
private final class ClaudeStderrTail: Sendable {
    private struct State {
        var lines: [String] = []
        var partial = ""
    }

    private let capacity: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(capacity: Int) {
        self.capacity = capacity
    }

    func append(_ bytes: UnsafeRawBufferPointer) {
        let text = String(decoding: bytes, as: UTF8.self)
        let capacity = self.capacity
        state.withLock { s in
            var pieces = (s.partial + text).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            s.partial = pieces.isEmpty ? "" : String(pieces.removeLast())
            s.lines += pieces.map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            if s.lines.count > capacity { s.lines.removeFirst(s.lines.count - capacity) }
            // Bound a runaway line without newlines.
            if s.partial.count > 4_000 { s.partial = String(s.partial.suffix(4_000)) }
        }
    }

    /// The collected lines, or nil if the process wrote nothing.
    var text: String? {
        state.withLock { s in
            var lines = s.lines
            if !s.partial.trimmingCharacters(in: .whitespaces).isEmpty { lines.append(s.partial) }
            let joined = lines.suffix(capacity).joined(separator: "\n")
            return joined.isEmpty ? nil : joined
        }
    }
}

// MARK: - Line splitting

/// Splits a byte stream into lines. Each byte is scanned once (with `memchr`), so a line of several
/// megabytes arriving in many small reads costs linear time. Empty lines are dropped; a trailing CR is removed.
struct ClaudeLineSplitter {
    private var buffer: [UInt8] = []
    /// Bytes at the start of `buffer` already known to contain no newline.
    private var scanned = 0

    mutating func append(_ chunk: UnsafeRawBufferPointer) -> [String] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(contentsOf: chunk)
        var lines: [String] = []
        var lineStart = 0
        buffer.withUnsafeBufferPointer { bytes in
            guard let base = bytes.baseAddress else { return }
            var searchFrom = scanned
            while searchFrom < bytes.count,
                  let hit = memchr(base + searchFrom, 0x0A, bytes.count - searchFrom) {
                let newline = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
                if let line = Self.line(bytes, from: lineStart, to: newline) { lines.append(line) }
                lineStart = newline + 1
                searchFrom = lineStart
            }
        }
        if lineStart > 0 { buffer.removeFirst(lineStart) }
        scanned = buffer.count
        return lines
    }

    /// The unterminated remainder, if any (call at EOF).
    mutating func finish() -> String? {
        defer {
            buffer.removeAll()
            scanned = 0
        }
        return buffer.withUnsafeBufferPointer { Self.line($0, from: 0, to: $0.count) }
    }

    private static func line(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> String? {
        var end = end
        if end > start, bytes[end - 1] == 0x0D { end -= 1 }
        guard end > start else { return nil }
        return String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<end]), as: UTF8.self)
    }
}
