import Foundation
import os

/// Writing to a pipe whose reader died must fail with EPIPE instead of killing the host process.
private let claudeShelfIgnoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

/// Launch settings for a disposable, one-shot Claude CLI interpretation process.
/// Contains only the CLI path, the model selected by the user (D6: never guessed or mapped),
/// the effort level and the fixed interpretation system prompt.
public struct ClaudeShelfLaunchConfig: Sendable, Equatable {
    public static let defaultSystemPrompt: String = ShelfInterpretationRequest.prompt

    public var executablePath: String
    /// Exact model value from the user's Claude CLI settings (e.g. "sonnet", "opus", "haiku").
    public var model: String
    /// Effort level for the one-line classification ("low" by default).
    public var effort: String
    /// Fixed interpretation prompt (never `SystemPrompt.base` or user instructions).
    public var systemPrompt: String

    public init(executablePath: String, model: String, effort: String = "low",
                systemPrompt: String = ClaudeShelfLaunchConfig.defaultSystemPrompt) {
        self.executablePath = executablePath
        self.model = model
        self.effort = effort
        self.systemPrompt = systemPrompt
    }

    /// Reuses the narrowest flag set already proven in `ClaudeLaunchConfig.arguments()`
    /// with no `extraArguments`, no built-in tools, no MCP servers, no slash commands and no session persistence.
    public func arguments() -> [String] {
        ClaudeLaunchConfig(
            executablePath: executablePath,
            model: model,
            effort: effort,
            systemPrompt: systemPrompt,
            workingDirectory: ""
        ).arguments()
    }
}

/// Claude CLI transport for `ShelfInterpreting` (spec 2026-12-22, D1; ticket 42).
///
/// Each interpretation runs in its own disposable `claude` process with only the fixed
/// interpretation prompt and an empty temporary working directory. The process is closed
/// after one interpretation (never reused, never shared with `AgentController` or `ClaudeSession`),
/// and a fresh standby process is prewarmed in the background for the next call.
///
/// The standby process never receives a Shelf list before `beforeSending` succeeds, and any
/// change of model, executable path, prompt or account closes the standby immediately.
@MainActor
public final class ClaudeShelfInterpreter: ShelfInterpreting {
    public typealias ConfigProvider = @MainActor () -> ClaudeShelfLaunchConfig?

    /// Default byte cap on one process's stdout stream (matches `HTTPModelTransport.replyLimit`).
    static let defaultReplyLimit = HTTPModelTransport.replyLimit

    private let configProvider: ConfigProvider
    private let readAccount: @MainActor () -> ClaudeAccountMark
    private let baseEnvironment: @Sendable () -> [String: String]
    private let prewarmStandby: Bool
    private let standbyDelayAfterUse: Duration
    private let exitGracePeriod: TimeInterval
    private let replyLimit: Int
    private let temporaryRoot: URL?

    private var activeProcesses: [UInt64: ClaudeShelfProcess] = [:]
    private var closingProcesses: [UInt64: ClaudeShelfProcess] = [:]
    private var standby: ClaudeShelfProcess?
    private var standbyLaunchTask: Task<Void, Never>?
    private var nextProcessID: UInt64 = 0
    private var isShutDown = false
    /// Test hook invoked after launch/promotion and before the final main-actor pre-write check.
    var beforeWriteHook: (@MainActor () async -> Void)?
    /// Test hook invoked on `writeQueue` at each `ClaudeShelfWriteStep`.
    var writeStepHook: (@Sendable (ClaudeShelfWriteStep) -> Void)?

    /// - Parameters:
    ///   - configProvider: Called before launching/promoting a process; nil means unavailable.
    ///   - prewarmStandby: Keep one idle spare process (fixed prompt only) for the next interpretation.
    public convenience init(configProvider: @escaping ConfigProvider, prewarmStandby: Bool = true) {
        let account = ClaudeAccountReader()
        self.init(
            configProvider: configProvider,
            readAccount: { account.read() },
            baseEnvironment: { ProcessInfo.processInfo.environment },
            prewarmStandby: prewarmStandby,
            standbyDelayAfterUse: .milliseconds(1500),
            exitGracePeriod: 1.0,
            replyLimit: Self.defaultReplyLimit,
            temporaryRoot: nil
        )
    }

    /// Designated initializer with injectable account, environment, timing and temp root for tests.
    init(configProvider: @escaping ConfigProvider,
         readAccount: @escaping @MainActor () -> ClaudeAccountMark,
         baseEnvironment: @escaping @Sendable () -> [String: String],
         prewarmStandby: Bool,
         standbyDelayAfterUse: Duration,
         exitGracePeriod: TimeInterval,
         replyLimit: Int = ClaudeShelfInterpreter.defaultReplyLimit,
         temporaryRoot: URL? = nil) {
        _ = claudeShelfIgnoreSIGPIPE
        self.configProvider = configProvider
        self.readAccount = readAccount
        self.baseEnvironment = baseEnvironment
        self.prewarmStandby = prewarmStandby
        self.standbyDelayAfterUse = standbyDelayAfterUse
        self.exitGracePeriod = exitGracePeriod
        self.replyLimit = replyLimit
        self.temporaryRoot = temporaryRoot
    }

    // MARK: ShelfInterpreting

    public func interpret(_ request: ShelfInterpretationRequest,
                          beforeSending: @escaping @Sendable () async throws -> Void) async throws -> String {
        guard !isShutDown else {
            throw ShelfInterpretationFailure.unavailable
        }
        standbyLaunchTask?.cancel()
        standbyLaunchTask = nil

        guard let initialConfig = resolvedConfig(for: request) else {
            discardStandby()
            throw ShelfInterpretationFailure.unavailable
        }
        let initialAccount = readAccount()
        guard initialAccount != .unknown else {
            discardStandby()
            throw ShelfInterpretationFailure.unavailable
        }
        dropMismatchedStandby(config: initialConfig, account: initialAccount)

        // Never send anything (not even to a warm standby) until `beforeSending` succeeds.
        try await beforeSending()
        try Task.checkCancellation()

        guard !isShutDown else {
            discardStandby()
            throw ShelfInterpretationFailure.unavailable
        }
        // Re-check config and account after the async gate.
        guard let config = resolvedConfig(for: request) else {
            discardStandby()
            throw ShelfInterpretationFailure.unavailable
        }
        let account = readAccount()
        guard account != .unknown, config == initialConfig, account == initialAccount else {
            discardStandby()
            throw ShelfInterpretationFailure.connectionChanged
        }

        // Promote a clean, matching standby when the account is known; otherwise launch fresh.
        let process: ClaudeShelfProcess
        if let spare = takeMatchingStandby(config: config, account: account) {
            process = spare
        } else {
            discardStandby()
            process = try launch(config: config, account: account)
        }

        activeProcesses[process.id] = process
        defer {
            activeProcesses.removeValue(forKey: process.id)
            retire(process)
            if !isShutDown {
                scheduleStandbyIfIdle()
            }
        }

        if let beforeWriteHook {
            await beforeWriteHook()
        }

        // Fails early, before the message is queued. The write queue repeats this check right before the commit
        // point (see `ClaudeShelfProcess.commitFirstByte`).
        if let failure = finalPreWriteFailure(for: request, expectedConfig: config, expectedAccount: account) {
            discardStandby()
            throw failure
        }

        let reply = try await process.runTurn(message: request.message, isStillCurrent: { [weak self] in
            guard let self else { return false }
            return self.finalPreWriteFailure(for: request, expectedConfig: config, expectedAccount: account) == nil
        }, stepHook: writeStepHook)
        if isShutDown { throw CancellationError() }
        return reply
    }

    private func finalPreWriteFailure(for request: ShelfInterpretationRequest,
                                      expectedConfig: ClaudeShelfLaunchConfig,
                                      expectedAccount: ClaudeAccountMark) -> ShelfInterpretationFailure? {
        if isShutDown { return .unavailable }
        guard let nowConfig = resolvedConfig(for: request) else { return .unavailable }
        let nowAccount = readAccount()
        guard nowAccount != .unknown, nowConfig == expectedConfig, nowAccount == expectedAccount else {
            return .connectionChanged
        }
        return nil
    }

    // MARK: Account & lifecycle

    /// Captures the current account mark for `ShelfInterpretationChannel.isCurrent`.
    /// Returns nil when the account cannot be identified (`.unknown`), so no channel is built.
    /// Does not expose `ClaudeAccountMark` or any identifier outside `GlideCore`.
    public func captureAccountCheck() -> (@MainActor () -> Bool)? {
        let captured = readAccount()
        guard captured != .unknown else { return nil }
        return { [weak self] in
            guard let self else { return false }
            let now = self.readAccount()
            return now != .unknown && now == captured
        }
    }

    /// Starts a warm standby process with the fixed interpretation prompt if none is waiting
    /// and the current account is known.
    public func prewarm() {
        guard !isShutDown else { return }
        standbyLaunchTask?.cancel()
        standbyLaunchTask = nil
        launchStandbyIfNeeded()
    }

    /// Closes the standby process and any unsent active process immediately if the config disappeared,
    /// changed model/path, or the signed-in account changed (or became unknown).
    public func syncConfiguration() {
        guard !isShutDown else {
            standbyLaunchTask?.cancel()
            standbyLaunchTask = nil
            discardStandby()
            invalidateUnsentActiveProcesses(config: nil, account: .unknown)
            return
        }
        guard let config = configProvider() else {
            standbyLaunchTask?.cancel()
            standbyLaunchTask = nil
            discardStandby()
            invalidateUnsentActiveProcesses(config: nil, account: .unknown)
            return
        }
        let account = readAccount()
        if account == .unknown {
            standbyLaunchTask?.cancel()
            standbyLaunchTask = nil
            discardStandby()
            invalidateUnsentActiveProcesses(config: config, account: .unknown)
            return
        }
        dropMismatchedStandby(config: config, account: account)
        invalidateUnsentActiveProcesses(config: config, account: account)
    }

    /// Permanently shuts down the interpreter: cancels any scheduled standby launch, refuses
    /// future interpretations, invalidates and terminates standby, active and closing processes
    /// asynchronously without blocking on `writeQueue`, waits up to one shared 300 ms `DispatchTime`
    /// deadline for SIGTERM, sends SIGKILL to all survivors before one shared short wait, and
    /// removes temp directories synchronously.
    public func shutdown() {
        isShutDown = true
        standbyLaunchTask?.cancel()
        standbyLaunchTask = nil
        let spare = standby
        standby = nil
        let running = Array(activeProcesses.values)
        activeProcesses.removeAll()
        let closing = Array(closingProcesses.values)
        closingProcesses.removeAll()
        let all = [spare].compactMap { $0 } + running + closing
        for process in all {
            process.beginShutdown()
        }
        let termDeadline: DispatchTime = .now() + .milliseconds(300)
        for process in all {
            process.waitForExit(until: termDeadline)
        }
        var killed: [ClaudeShelfProcess] = []
        for process in all {
            if process.sendSIGKILLIfRunning() {
                killed.append(process)
            }
        }
        let killDeadline: DispatchTime = .now() + .milliseconds(150)
        for process in killed {
            process.waitForExit(until: killDeadline)
        }
        for process in all {
            process.cleanupWorkingDirectory()
        }
    }

    // MARK: Test hooks

    var standbyPID: Int32? { standby?.pid }
    var standbyIsInitialized: Bool { standby?.isInitialized ?? false }
    var standbyHasBufferedRemainder: Bool { standby?.hasBufferedRemainder ?? false }
    var activePIDs: [Int32] { activeProcesses.values.map(\.pid) }
    var closingPIDs: [Int32] { closingProcesses.values.map(\.pid) }

    /// Test helper for verifying full-pipe shutdown with messages larger than `ShelfInterpretationRequest` allows.
    func interpretRawForTesting(message: String, systemPrompt: String = ShelfInterpretationRequest.prompt) async throws -> String {
        guard !isShutDown else { throw ShelfInterpretationFailure.unavailable }
        guard let config = configProvider().map({ cfg -> ClaudeShelfLaunchConfig in
            var copy = cfg
            copy.systemPrompt = systemPrompt
            return copy
        }) else {
            throw ShelfInterpretationFailure.unavailable
        }
        let account = readAccount()
        guard account != .unknown else { throw ShelfInterpretationFailure.unavailable }
        let process = try launch(config: config, account: account)
        activeProcesses[process.id] = process
        defer {
            activeProcesses.removeValue(forKey: process.id)
            retire(process)
            if !isShutDown { scheduleStandbyIfIdle() }
        }
        return try await process.runTurn(message: message, isStillCurrent: { true }, stepHook: writeStepHook)
    }

    // MARK: Standby management

    private func resolvedConfig(for request: ShelfInterpretationRequest) -> ClaudeShelfLaunchConfig? {
        guard var config = configProvider() else { return nil }
        config.systemPrompt = request.systemPrompt
        return config
    }

    private func dropMismatchedStandby(config: ClaudeShelfLaunchConfig, account: ClaudeAccountMark) {
        guard let spare = standby else { return }
        let matches = spare.isUsableAsStandby
            && spare.config == config
            && account != .unknown
            && spare.account == account
        if !matches {
            discardStandby()
        }
    }

    private func takeMatchingStandby(config: ClaudeShelfLaunchConfig,
                                     account: ClaudeAccountMark) -> ClaudeShelfProcess? {
        guard let spare = standby else { return nil }
        guard spare.isUsableAsStandby,
              spare.config == config,
              account != .unknown,
              spare.account == account else {
            return nil
        }
        standby = nil
        return spare
    }

    private func invalidateUnsentActiveProcesses(config: ClaudeShelfLaunchConfig?, account: ClaudeAccountMark) {
        let stale = activeProcesses.values.filter { process in
            guard let config, account != .unknown else { return true }
            return process.config.executablePath != config.executablePath
                || process.config.model != config.model
                || process.config.effort != config.effort
                || process.account != account
        }
        // A process that already got the first byte refuses the invalidation and finishes its turn.
        for process in stale where process.invalidateBeforeWrite() {
            activeProcesses.removeValue(forKey: process.id)
            closingProcesses[process.id] = process
        }
    }

    private func discardStandby() {
        guard let spare = standby else { return }
        standby = nil
        retire(spare)
    }

    private func retire(_ process: ClaudeShelfProcess) {
        if !process.hasExited {
            closingProcesses[process.id] = process
        }
        process.terminate()
    }

    private func scheduleStandbyIfIdle() {
        guard !isShutDown, prewarmStandby, activeProcesses.isEmpty, standby == nil else { return }
        standbyLaunchTask?.cancel()
        standbyLaunchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: self?.standbyDelayAfterUse ?? .milliseconds(1500))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.launchStandbyIfNeeded()
        }
    }

    private func launchStandbyIfNeeded() {
        standbyLaunchTask = nil
        guard !isShutDown, prewarmStandby, activeProcesses.isEmpty, standby == nil else { return }
        guard let config = configProvider() else { return }
        let account = readAccount()
        guard account != .unknown else { return }
        guard let spare = try? launch(config: config, account: account) else { return }
        standby = spare
    }

    private func launch(config: ClaudeShelfLaunchConfig,
                        account: ClaudeAccountMark) throws -> ClaudeShelfProcess {
        nextProcessID += 1
        let id = nextProcessID
        return try ClaudeShelfProcess.launch(
            id: id,
            config: config,
            account: account,
            environment: ClaudeLaunchConfig.sanitizedEnvironment(baseEnvironment()),
            exitGracePeriod: exitGracePeriod,
            replyLimit: replyLimit,
            temporaryRoot: temporaryRoot,
            onExit: { [weak self] exitedID in
                guard let self else { return }
                if self.standby?.id == exitedID { self.standby = nil }
                self.closingProcesses.removeValue(forKey: exitedID)
            }
        )
    }
}

// MARK: - Single-use child process

/// Points on the write queue where a test can act.
enum ClaudeShelfWriteStep: Sendable {
    /// Before the account and configuration are read again.
    case beforeAccountCheck
    /// After that check said "go on", with only `commitFirstByte` left.
    case beforeFirstByte
    /// The first byte is in the pipe, the rest is not written yet.
    case afterFirstByte
}

/// One disposable `claude` process for Shelf interpretation.
/// Runs in its own freshly created empty temporary directory (deleted on exit).
/// Never serves more than one user message.
private final class ClaudeShelfProcess: @unchecked Sendable {
    private struct State: Sendable {
        var isInitialized = false
        var standbyTainted = false
        var splitter: ClaudeShelfLineSplitter
        var invalidatedBeforeWrite = false
        var hasSeenTurn = false
        var hasStartedWrite = false
        var terminated = false
        var wasCancelled = false
        var timedOutWaitingForExit = false
        var hasExited = false
        var hadIOError = false
        var continuation: CheckedContinuation<String, Error>?
        var continuationResolved = false
        var accumulator = ClaudeShelfReplyAccumulator()
        var exitWatchdogScheduled = false

        var hasBufferedRemainder: Bool { splitter.hasBufferedBytes }
    }

    let id: UInt64
    let config: ClaudeShelfLaunchConfig
    let account: ClaudeAccountMark
    var pid: Int32 { process.processIdentifier }

    private let process: Process
    private let stdin: FileHandle
    private let writeQueue: DispatchQueue
    private let workingDirectory: URL
    private let exitGracePeriod: TimeInterval
    private let replyLimit: Int
    private let exitGroup = DispatchGroup()
    private let state: OSAllocatedUnfairLock<State>
    /// Accessed exclusively on `writeQueue` (or in `deinit`).
    private var stdinClosed = false

    var isInitialized: Bool { state.withLock { $0.isInitialized } }
    var hasBufferedRemainder: Bool { state.withLock { $0.hasBufferedRemainder } }
    var hasExited: Bool { state.withLock { $0.hasExited } }

    var isUsableAsStandby: Bool {
        process.isRunning && state.withLock {
            $0.isInitialized && !$0.standbyTainted && !$0.hasBufferedRemainder && !$0.invalidatedBeforeWrite
                && !$0.hasSeenTurn && !$0.terminated && !$0.hasExited
        }
    }

    private init(id: UInt64, config: ClaudeShelfLaunchConfig, account: ClaudeAccountMark,
                 process: Process, stdin: FileHandle, workingDirectory: URL,
                 exitGracePeriod: TimeInterval, replyLimit: Int) {
        self.id = id
        self.config = config
        self.account = account
        self.process = process
        self.stdin = stdin
        self.workingDirectory = workingDirectory
        self.exitGracePeriod = exitGracePeriod
        self.replyLimit = replyLimit
        self.state = OSAllocatedUnfairLock(initialState: State(splitter: ClaudeShelfLineSplitter(maxBytes: replyLimit)))
        self.writeQueue = DispatchQueue(label: "app.hyperglide.claude.shelf.stdin.\(id)", qos: .userInteractive)
    }

    deinit {
        if !stdinClosed { try? stdin.close() }
    }

    static func launch(id: UInt64, config: ClaudeShelfLaunchConfig, account: ClaudeAccountMark,
                       environment: [String: String], exitGracePeriod: TimeInterval,
                       replyLimit: Int, temporaryRoot: URL?,
                       onExit: @escaping @MainActor @Sendable (UInt64) -> Void) throws -> ClaudeShelfProcess {
        guard ClaudeCLI.isExecutableFile(config.executablePath) else {
            throw ShelfInterpretationFailure.unavailable
        }
        let workingDirectory = try makeEmptyWorkingDirectory(in: temporaryRoot)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: config.executablePath)
        process.arguments = config.arguments()
        process.currentDirectoryURL = workingDirectory
        process.environment = environment
        process.qualityOfService = .userInteractive

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let child = ClaudeShelfProcess(
            id: id,
            config: config,
            account: account,
            process: process,
            stdin: stdinPipe.fileHandleForWriting,
            workingDirectory: workingDirectory,
            exitGracePeriod: exitGracePeriod,
            replyLimit: replyLimit
        )

        let stdoutDone = DispatchSemaphore(value: 0)
        let stderrDone = DispatchSemaphore(value: 0)
        child.exitGroup.enter()

        process.terminationHandler = { [child, workingDirectory, onExit] finished in
            child.exitGroup.leave()
            let reason = finished.terminationReason
            let status = finished.terminationStatus
            DispatchQueue.global(qos: .utility).async {
                let stdoutFinished = stdoutDone.wait(timeout: .now() + 2) == .success
                _ = stderrDone.wait(timeout: .now() + 0.5)
                try? FileManager.default.removeItem(at: workingDirectory)
                child.handleExit(reason: reason, status: status, stdoutFinished: stdoutFinished)
                DispatchQueue.main.async { MainActor.assumeIsolated { onExit(id) } }
            }
        }

        do {
            try process.run()
        } catch {
            child.exitGroup.leave()
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            try? FileManager.default.removeItem(at: workingDirectory)
            throw ShelfInterpretationFailure.unavailable
        }

        child.startStdoutReader(stdoutPipe.fileHandleForReading, done: stdoutDone)
        Self.startStderrDrainer(stderrPipe.fileHandleForReading, done: stderrDone, id: id)
        return child
    }

    /// - Parameter isStillCurrent: Reads the account and configuration again right before the first byte is written.
    func runTurn(message: String, isStillCurrent: @escaping @MainActor @Sendable () -> Bool,
                 stepHook: (@Sendable (ClaudeShelfWriteStep) -> Void)?) async throws -> String {
        let encoded = ClaudeStreamEncoder.userMessage(text: message, imageJPEG: nil, priority: nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let action = state.withLock { s -> TurnStartAction in
                    if s.invalidatedBeforeWrite {
                        s.continuationResolved = true
                        return .fail(ShelfInterpretationFailure.connectionChanged)
                    }
                    guard !s.hasSeenTurn, !s.standbyTainted, !s.hasBufferedRemainder else {
                        return .fail(ShelfInterpretationFailure.failed)
                    }
                    if s.wasCancelled {
                        s.continuationResolved = true
                        return .fail(CancellationError())
                    }
                    if s.hasExited {
                        s.continuationResolved = true
                        return .fail(ShelfInterpretationFailure.failed)
                    }
                    s.hasSeenTurn = true
                    s.continuation = continuation
                    return .proceed
                }
                switch action {
                case .fail(let error):
                    continuation.resume(throwing: error)
                case .proceed:
                    sendUserMessage(encoded, isStillCurrent: isStillCurrent, stepHook: stepHook)
                }
            }
        } onCancel: {
            self.cancelAndTerminate()
        }
    }

    private enum TurnStartAction {
        case proceed
        case fail(Error)
    }

    func cancelAndTerminate() {
        let shouldSignal = state.withLock { s -> Bool in
            s.wasCancelled = true
            guard !s.terminated else { return false }
            s.terminated = true
            return true
        }
        closeStdinAsync()
        if shouldSignal {
            sendTerminationSignals()
        }
    }

    func terminate() {
        let shouldSignal = state.withLock { s -> Bool in
            guard !s.terminated else { return false }
            s.terminated = true
            return true
        }
        closeStdinAsync()
        if shouldSignal {
            sendTerminationSignals()
        }
    }

    /// Returns true when no byte of the message was written, and then none ever will be (see `commitFirstByte`).
    /// Returns false, changing nothing, when writing has begun.
    @discardableResult
    func invalidateBeforeWrite() -> Bool {
        let (unsent, shouldSignal) = state.withLock { s -> (Bool, Bool) in
            guard !s.hasStartedWrite else { return (false, false) }
            s.invalidatedBeforeWrite = true
            guard !s.terminated else { return (true, false) }
            s.terminated = true
            return (true, true)
        }
        guard unsent else { return false }
        closeStdinAsync()
        if shouldSignal {
            sendTerminationSignals()
        }
        return true
    }

    func beginShutdown() {
        let shouldSignal = state.withLock { s -> Bool in
            s.wasCancelled = true
            if !s.hasStartedWrite { s.invalidatedBeforeWrite = true }
            guard !s.terminated else { return false }
            s.terminated = true
            return true
        }
        if shouldSignal, process.isRunning {
            process.terminate()
        }
        closeStdinAsync()
    }

    func waitForExit(until deadline: DispatchTime) {
        guard .now() < deadline else { return }
        _ = exitGroup.wait(timeout: deadline)
    }

    func sendSIGKILLIfRunning() -> Bool {
        guard process.isRunning else { return false }
        kill(process.processIdentifier, SIGKILL)
        return true
    }

    func cleanupWorkingDirectory() {
        try? FileManager.default.removeItem(at: workingDirectory)
    }

    private func sendTerminationSignals() {
        guard process.isRunning else { return }
        process.terminate()
        let process = self.process
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    private func sendUserMessage(_ line: String, isStillCurrent: @escaping @MainActor @Sendable () -> Bool,
                                 stepHook: (@Sendable (ClaudeShelfWriteStep) -> Void)?) {
        let data = Data(line.utf8)
        writeQueue.async { [self] in
            stepHook?(.beforeAccountCheck)
            // The account reader belongs to the main actor. Waiting for it here can't deadlock: the main actor never
            // waits for `writeQueue`, not even in `shutdown()`.
            let isCurrent = DispatchQueue.main.sync { MainActor.assumeIsolated { isStillCurrent() } }
            if !isCurrent { invalidateBeforeWrite() }
            stepHook?(.beforeFirstByte)

            switch commitFirstByte(of: data) {
            case .stopped(let pending):
                closeStdin()
                pending?.resume(throwing: ShelfInterpretationFailure.connectionChanged)
            case .failed:
                failWriting()
            case .sent:
                stepHook?(.afterFirstByte)
                do {
                    try stdin.write(contentsOf: data.dropFirst())
                } catch {
                    failWriting()
                }
            }
        }
    }

    /// Ends the process too: one that closed its input but stays alive in silence would never report an exit, and the
    /// exit is what answers the caller. Runs on `writeQueue`.
    private func failWriting() {
        state.withLock { $0.hadIOError = true }
        closeStdin()
        terminate()
    }

    private enum FirstByteOutcome: Sendable {
        case sent
        /// Nothing was written. Carries the continuation to fail with `.connectionChanged`; nil when `handleExit` resumes it.
        case stopped(CheckedContinuation<String, Error>?)
        /// Nothing was written, because the pipe is closed or broken.
        case failed
    }

    /// The commit point of the message: writes its first byte in the same critical section that checks for a stop.
    ///
    /// Everything that stops an unsent message (`invalidateBeforeWrite`, `beginShutdown`, `cancelAndTerminate`,
    /// `terminate`) sets its flag under the same `state` lock, so there are only two orders:
    /// - the stop comes first: this method sees it and no byte is ever written;
    /// - the byte comes first: the stop sees `hasStartedWrite`, and the message counts as sent.
    /// `hasStartedWrite` is set only when the byte is really in the pipe.
    ///
    /// The lock is never held across a blocking write: the descriptor is non-blocking for this one byte, and a full pipe
    /// is waited for outside the lock, checking for a stop again before each attempt. The rest of the message is written
    /// as an ordinary blocking write without the lock; `shutdown()` ends it by killing the reader (EPIPE).
    ///
    /// What can't be detected: a change of the CLI's own sign-in on disk after the last account check that nobody reported
    /// to Hyperglide, and one the CLI makes inside its own process. Neither goes through this lock.
    ///
    /// Runs on `writeQueue`, the only place that closes the descriptor, so its number can't be reused meanwhile.
    private func commitFirstByte(of data: Data) -> FirstByteOutcome {
        let firstByte = Array(data.prefix(1))
        let descriptor = stdinClosed ? -1 : stdin.fileDescriptor
        let flags = descriptor >= 0 ? fcntl(descriptor, F_GETFL) : -1
        let isNonBlocking = flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0
        defer {
            if isNonBlocking { _ = fcntl(descriptor, F_SETFL, flags) }
        }
        while true {
            let outcome = state.withLock { s -> FirstByteOutcome? in
                if s.invalidatedBeforeWrite {
                    let pending = (s.wasCancelled || s.continuationResolved) ? nil : s.continuation
                    if pending != nil {
                        s.continuationResolved = true
                        s.continuation = nil
                    }
                    return .stopped(pending)
                }
                guard !s.wasCancelled, !s.terminated, !s.hasExited else { return .stopped(nil) }
                guard isNonBlocking else { return .failed }
                if write(descriptor, firstByte, 1) == 1 {
                    s.hasStartedWrite = true
                    return .sent
                }
                return errno == EAGAIN || errno == EINTR ? nil : .failed
            }
            if let outcome { return outcome }
            var waiting = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            _ = poll(&waiting, 1, 20)
        }
    }

    private func writeControlError(requestID: String, subtype: String) {
        let line = ClaudeStreamEncoder.controlError(
            requestID: requestID,
            message: "Hyperglide doesn't support \(subtype.isEmpty ? "this request" : subtype)"
        )
        let data = Data(line.utf8)
        writeQueue.async { [self] in
            guard !stdinClosed else { return }
            do {
                try stdin.write(contentsOf: data)
            } catch {
                closeStdin()
            }
        }
    }

    private func closeStdinAsync() {
        writeQueue.async { [self] in closeStdin() }
    }

    private func closeStdin() {
        guard !stdinClosed else { return }
        stdinClosed = true
        try? stdin.close()
    }

    /// Reads a pipe until real EOF (`read == 0`), distinguishing I/O errors other than `EINTR`.
    private static func readPipeUntilEOF(_ handle: FileHandle, bufferSize: Int = 64 * 1024,
                                         _ onChunk: (UnsafeRawBufferPointer) -> Void) -> Bool {
        withExtendedLifetime(handle) {
            let fd = handle.fileDescriptor
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 16)
            defer { buffer.deallocate() }
            while true {
                let n = read(fd, buffer.baseAddress, bufferSize)
                if n > 0 {
                    onChunk(UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
                } else if n == 0 {
                    return true
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
        }
    }

    private func startStdoutReader(_ handle: FileHandle, done: DispatchSemaphore) {
        let limit = replyLimit
        let thread = Thread { [weak self] in
            var bytesRead = 0
            var stoppedForLimit = false
            let readCleanly = Self.readPipeUntilEOF(handle) { chunk in
                guard let self, !stoppedForLimit else { return }
                bytesRead += chunk.count
                if bytesRead > limit {
                    stoppedForLimit = true
                    self.handleStdoutOverflow()
                    return
                }
                if self.appendAndConsumeStdoutChunk(chunk) {
                    stoppedForLimit = true
                }
            }
            if !readCleanly, let self {
                self.handleStdoutReadError()
            } else if !stoppedForLimit, let self {
                self.finishStdoutRemainder()
            }
            try? handle.close()
            done.signal()
        }
        thread.name = "app.hyperglide.claude.shelf.stdout.\(id)"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func handleStdoutReadError() {
        let shouldTerminate = state.withLock { s -> Bool in
            s.hadIOError = true
            if s.hasSeenTurn {
                s.accumulator.recordFailure(.failed)
                return false
            }
            s.standbyTainted = true
            return true
        }
        if shouldTerminate {
            terminate()
        }
    }

    private func handleStdoutOverflow() {
        state.withLock { s in
            if s.hasSeenTurn {
                s.accumulator.recordFailure(.failed)
            } else {
                s.standbyTainted = true
            }
        }
        terminate()
    }

    /// Appends `chunk` to `s.splitter` and consumes completed lines inside the SAME state lock that
    /// promotion checks (`isUsableAsStandby` / `runTurn`), keeping `hasBufferedRemainder` atomic.
    /// Returns `true` when the splitter overflowed and the process is being terminated.
    private func appendAndConsumeStdoutChunk(_ chunk: UnsafeRawBufferPointer) -> Bool {
        var controlErrors: [(String, String)] = []
        var closeStdinNow = false
        var startWatchdog = false
        var terminateStandbyNow = false
        var didOverflow = false

        state.withLock { s in
            switch s.splitter.append(chunk) {
            case .overflow:
                didOverflow = true
                if s.hasSeenTurn {
                    s.accumulator.recordFailure(.failed)
                } else {
                    s.standbyTainted = true
                    terminateStandbyNow = true
                }
                return
            case .lines(let lines):
                self.consumeLocked(&s, lines: lines, controlErrors: &controlErrors,
                                   closeStdinNow: &closeStdinNow, startWatchdog: &startWatchdog,
                                   terminateStandbyNow: &terminateStandbyNow)
            }
        }

        if didOverflow {
            terminate()
            return true
        }
        dispatchStdoutSideEffects(controlErrors: controlErrors, closeStdinNow: closeStdinNow,
                                  startWatchdog: startWatchdog, terminateStandbyNow: terminateStandbyNow)
        return false
    }

    private func finishStdoutRemainder() {
        var controlErrors: [(String, String)] = []
        var closeStdinNow = false
        var startWatchdog = false
        var terminateStandbyNow = false

        state.withLock { s in
            guard let last = s.splitter.finish() else { return }
            self.consumeLocked(&s, lines: [last], controlErrors: &controlErrors,
                               closeStdinNow: &closeStdinNow, startWatchdog: &startWatchdog,
                               terminateStandbyNow: &terminateStandbyNow)
        }

        dispatchStdoutSideEffects(controlErrors: controlErrors, closeStdinNow: closeStdinNow,
                                  startWatchdog: startWatchdog, terminateStandbyNow: terminateStandbyNow)
    }

    private func consumeLocked(_ s: inout State, lines: [Data],
                               controlErrors: inout [(String, String)],
                               closeStdinNow: inout Bool,
                               startWatchdog: inout Bool,
                               terminateStandbyNow: inout Bool) {
        for lineData in lines {
            if !s.hasSeenTurn {
                switch ClaudeShelfReplyAccumulator.classifyStandbyLine(lineData) {
                case .initialized:
                    if s.accumulator.noteStandbyInitialized() {
                        s.isInitialized = true
                    } else {
                        s.standbyTainted = true
                        terminateStandbyNow = true
                    }
                case .benign:
                    break
                case .controlRequest(let requestID, let subtype):
                    s.standbyTainted = true
                    terminateStandbyNow = true
                    controlErrors.append((requestID, subtype))
                case .tainted:
                    s.standbyTainted = true
                    terminateStandbyNow = true
                }
                continue
            }
            let action = s.accumulator.ingest(lineData: lineData)
            if let request = action.controlRequest {
                controlErrors.append(request)
            }
            if action.shouldCloseStdin {
                closeStdinNow = true
                if !s.exitWatchdogScheduled {
                    s.exitWatchdogScheduled = true
                    startWatchdog = true
                }
            }
        }
    }

    private func dispatchStdoutSideEffects(controlErrors: [(String, String)],
                                           closeStdinNow: Bool,
                                           startWatchdog: Bool,
                                           terminateStandbyNow: Bool) {
        for (requestID, subtype) in controlErrors {
            writeControlError(requestID: requestID, subtype: subtype)
        }
        if terminateStandbyNow {
            terminate()
            return
        }
        if closeStdinNow {
            closeStdinAsync()
        }
        if startWatchdog {
            scheduleExitWatchdog()
        }
    }

    private func scheduleExitWatchdog() {
        let grace = max(0.05, exitGracePeriod)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) { [weak self] in
            guard let self else { return }
            let stillRunning = self.state.withLock { s -> Bool in
                guard !s.hasExited else { return false }
                s.timedOutWaitingForExit = true
                return true
            }
            if stillRunning {
                self.terminate()
            }
        }
    }

    private func handleExit(reason: Process.TerminationReason, status: Int32, stdoutFinished: Bool) {
        let outcome = state.withLock { s -> (continuation: CheckedContinuation<String, Error>?, result: Result<String, Error>?) in
            s.hasExited = true
            if !stdoutFinished { s.hadIOError = true }
            guard let continuation = s.continuation, !s.continuationResolved else {
                return (nil, nil)
            }
            s.continuationResolved = true
            s.continuation = nil
            if s.wasCancelled {
                return (continuation, .failure(CancellationError()))
            }
            // The stopped process may be gone before the write queue gets to say why.
            if s.invalidatedBeforeWrite {
                return (continuation, .failure(ShelfInterpretationFailure.connectionChanged))
            }
            if s.timedOutWaitingForExit {
                return (continuation, .failure(ShelfInterpretationFailure.failed))
            }
            let replyResult = s.accumulator.finalize(exitReason: reason, exitStatus: status, hadIOError: s.hadIOError)
            switch replyResult {
            case .success(let text): return (continuation, .success(text))
            case .failure(let failure): return (continuation, .failure(failure))
            }
        }
        if let continuation = outcome.continuation, let result = outcome.result {
            continuation.resume(with: result)
        }
    }

    private static func startStderrDrainer(_ handle: FileHandle, done: DispatchSemaphore, id: UInt64) {
        let thread = Thread {
            ClaudePipeReading.readUntilEOF(handle, bufferSize: 16 * 1024) { _ in }
            try? handle.close()
            done.signal()
        }
        thread.name = "app.hyperglide.claude.shelf.stderr.\(id)"
        thread.qualityOfService = .utility
        thread.start()
    }

    private static func makeEmptyWorkingDirectory(in root: URL?) throws -> URL {
        let base = root ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("hyperglide-shelf-interpret-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            return directory
        } catch {
            throw ShelfInterpretationFailure.unavailable
        }
    }
}

// MARK: - Strict stream-json accumulator

/// Strictly validates the stdout stream of a single-turn Claude CLI interpretation process.
/// Keeps every line read until EOF so a second end, late text, unreadable JSON, non-zero exit
/// or contradictory stop reason always fails with `ShelfInterpretationFailure`.
struct ClaudeShelfReplyAccumulator: Sendable {
    enum StandbyLine: Equatable {
        case initialized
        case benign
        case controlRequest(requestID: String, subtype: String)
        case tainted
    }

    struct IngestAction: Equatable {
        var shouldCloseStdin = false
        var controlRequest: (String, String)?

        static func == (lhs: IngestAction, rhs: IngestAction) -> Bool {
            lhs.shouldCloseStdin == rhs.shouldCloseStdin
                && lhs.controlRequest?.0 == rhs.controlRequest?.0
                && lhs.controlRequest?.1 == rhs.controlRequest?.1
        }
    }

    static let normalStopReasons: Set<String> = ["end_turn", "stop"]
    static let normalTerminalReasons: Set<String> = ["completed"]

    private var initCount = 0
    private var sawStreamEvent = false
    private var sawStreamText = false
    private var streamedText = ""
    private var messageStartCount = 0
    private var streamTextBlockCount = 0
    private var openBlockIndex: Int?
    private var openBlockType: String?
    private var assistantCount = 0
    private var assistantText: String?
    private var assistantStopReason: String?
    private var messageStopCount = 0
    private var stopReasons: [String] = []
    private var resultCount = 0
    private var resultIsError = false
    private var resultSubtype = ""
    private var resultText: String?
    private var resultStopReason: String?
    private var resultTerminalReason: String?
    private var failure: ShelfInterpretationFailure?

    /// Transfers a `system/init` observed while idling into this accumulator.
    /// Returns false if a second `init` arrives.
    mutating func noteStandbyInitialized() -> Bool {
        initCount += 1
        guard initCount == 1 else {
            recordFailure(.failed)
            return false
        }
        return true
    }

    private static func strictInt(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let intVal = number.intValue
        return Double(intVal) == number.doubleValue ? intVal : nil
    }

    static func classifyStandbyLine(_ lineData: Data) -> StandbyLine {
        guard let line = String(data: lineData, encoding: .utf8),
              !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
              let type = obj["type"] as? String else {
            return .tainted
        }
        switch type {
        case "system":
            if let rawSubtype = obj["subtype"], !(rawSubtype is NSNull) {
                guard let subtype = rawSubtype as? String else { return .tainted }
                return subtype == "init" ? .initialized : .benign
            }
            return .benign
        case "rate_limit_event":
            return .benign
        case "control_request":
            let request = obj["request"] as? [String: Any] ?? [:]
            return .controlRequest(requestID: obj["request_id"] as? String ?? "",
                                   subtype: request["subtype"] as? String ?? "")
        default:
            return .tainted
        }
    }

    mutating func recordFailure(_ reason: ShelfInterpretationFailure) {
        if failure == nil { failure = reason }
    }

    mutating func ingest(lineData: Data) -> IngestAction {
        guard let line = String(data: lineData, encoding: .utf8) else {
            recordFailure(.failed)
            return IngestAction(shouldCloseStdin: true)
        }
        if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return IngestAction()
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
              let type = obj["type"] as? String else {
            recordFailure(.failed)
            return IngestAction(shouldCloseStdin: true)
        }

        // Anything arriving after the first `result` contradicts a single clean end.
        if resultCount > 0 {
            recordFailure(.cutOff)
            return IngestAction(shouldCloseStdin: true)
        }

        switch type {
        case "system":
            var subtype: String?
            if let rawSubtype = obj["subtype"], !(rawSubtype is NSNull) {
                guard let parsed = rawSubtype as? String else {
                    recordFailure(.failed)
                    return IngestAction(shouldCloseStdin: true)
                }
                subtype = parsed
            }
            if subtype == "init" {
                initCount += 1
                if initCount > 1 || sawStreamEvent || assistantCount > 0 {
                    recordFailure(.failed)
                    return IngestAction(shouldCloseStdin: true)
                }
            }
            return IngestAction()

        case "stream_event":
            return ingestStreamEvent(obj)

        case "assistant":
            return ingestAssistant(obj)

        case "result":
            return ingestResult(obj)

        case "control_request":
            let request = obj["request"] as? [String: Any] ?? [:]
            recordFailure(.failed)
            return IngestAction(
                shouldCloseStdin: true,
                controlRequest: (obj["request_id"] as? String ?? "", request["subtype"] as? String ?? "")
            )

        case "rate_limit_event":
            return IngestAction()

        default:
            recordFailure(.failed)
            return IngestAction(shouldCloseStdin: true)
        }
    }

    private mutating func ingestStreamEvent(_ obj: [String: Any]) -> IngestAction {
        sawStreamEvent = true
        guard let event = obj["event"] as? [String: Any],
              let eventType = event["type"] as? String else {
            recordFailure(.failed)
            return IngestAction(shouldCloseStdin: true)
        }

        switch eventType {
        case "message_start":
            messageStartCount += 1
            if messageStartCount > 1 || messageStopCount > 0 || !stopReasons.isEmpty {
                recordFailure(.cutOff)
                return IngestAction(shouldCloseStdin: true)
            }
            if let rawMessage = event["message"], !(rawMessage is NSNull) {
                guard let message = rawMessage as? [String: Any] else {
                    recordFailure(.failed)
                    return IngestAction(shouldCloseStdin: true)
                }
                if let rawContent = message["content"], !(rawContent is NSNull) {
                    guard let content = rawContent as? [Any] else {
                        recordFailure(.failed)
                        return IngestAction(shouldCloseStdin: true)
                    }
                    if !content.isEmpty {
                        recordFailure(.cutOff)
                        return IngestAction(shouldCloseStdin: true)
                    }
                }
            }
            return IngestAction()

        case "content_block_start":
            if messageStartCount == 0 || messageStopCount > 0 || !stopReasons.isEmpty || openBlockIndex != nil {
                recordFailure(.cutOff)
                return IngestAction(shouldCloseStdin: true)
            }
            guard let index = Self.strictInt(event["index"]), index >= 0 else {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            guard let block = event["content_block"] as? [String: Any],
                  let blockType = block["type"] as? String else {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            switch blockType {
            case "text":
                streamTextBlockCount += 1
                if streamTextBlockCount > 1 {
                    recordFailure(.cutOff)
                    return IngestAction(shouldCloseStdin: true)
                }
                if let rawText = block["text"], !(rawText is NSNull) {
                    guard let text = rawText as? String else {
                        recordFailure(.failed)
                        return IngestAction(shouldCloseStdin: true)
                    }
                    if !text.isEmpty {
                        recordFailure(.cutOff)
                        return IngestAction(shouldCloseStdin: true)
                    }
                }
            case "thinking", "redacted_thinking":
                break
            default:
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            openBlockIndex = index
            openBlockType = blockType
            return IngestAction()

        case "content_block_delta":
            if messageStartCount == 0 || messageStopCount > 0 || !stopReasons.isEmpty {
                recordFailure(.cutOff)
                return IngestAction(shouldCloseStdin: true)
            }
            guard let currentIndex = openBlockIndex, let currentType = openBlockType else {
                recordFailure(.cutOff)
                return IngestAction(shouldCloseStdin: true)
            }
            guard let index = Self.strictInt(event["index"]), index == currentIndex else {
                recordFailure(.cutOff)
                return IngestAction(shouldCloseStdin: true)
            }
            guard let delta = event["delta"] as? [String: Any],
                  let kind = delta["type"] as? String else {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            switch kind {
            case "text_delta":
                guard currentType == "text" else {
                    recordFailure(.failed)
                    return IngestAction(shouldCloseStdin: true)
                }
                guard let part = delta["text"] as? String else {
                    recordFailure(.failed)
                    return IngestAction(shouldCloseStdin: true)
                }
                streamedText += part
                sawStreamText = true
                return IngestAction()
            case "thinking_delta", "signature_delta":
                guard currentType == "thinking" || currentType == "redacted_thinking" else {
                    recordFailure(.failed)
                    return IngestAction(shouldCloseStdin: true)
                }
                // Explicitly recognized reasoning fields reported apart from content.
                return IngestAction()
            default:
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }

        case "content_block_stop":
            if messageStartCount == 0 || messageStopCount > 0 {
                recordFailure(.cutOff)
                return IngestAction(shouldCloseStdin: true)
            }
            guard let currentIndex = openBlockIndex,
                  let index = Self.strictInt(event["index"]), index == currentIndex else {
                recordFailure(.cutOff)
                return IngestAction(shouldCloseStdin: true)
            }
            openBlockIndex = nil
            openBlockType = nil
            return IngestAction()

        case "message_delta":
            if messageStartCount == 0 || messageStopCount > 0 || openBlockIndex != nil {
                recordFailure(.cutOff)
                return IngestAction(shouldCloseStdin: true)
            }
            if let rawDelta = event["delta"], !(rawDelta is NSNull) {
                guard let delta = rawDelta as? [String: Any] else {
                    recordFailure(.failed)
                    return IngestAction(shouldCloseStdin: true)
                }
                if let rawReason = delta["stop_reason"], !(rawReason is NSNull) {
                    guard let reason = rawReason as? String else {
                        recordFailure(.failed)
                        return IngestAction(shouldCloseStdin: true)
                    }
                    stopReasons.append(reason)
                }
            }
            return IngestAction()

        case "message_stop":
            if messageStartCount == 0 || openBlockIndex != nil {
                recordFailure(.cutOff)
                return IngestAction(shouldCloseStdin: true)
            }
            messageStopCount += 1
            if messageStopCount > 1 {
                recordFailure(.cutOff)
                return IngestAction(shouldCloseStdin: true)
            }
            return IngestAction()

        case "ping":
            if messageStopCount > 0 {
                recordFailure(.cutOff)
                return IngestAction(shouldCloseStdin: true)
            }
            return IngestAction()

        default:
            recordFailure(messageStopCount > 0 ? .cutOff : .failed)
            return IngestAction(shouldCloseStdin: true)
        }
    }

    private mutating func ingestAssistant(_ obj: [String: Any]) -> IngestAction {
        if messageStopCount > 0 || (messageStartCount > 0 && openBlockIndex != nil) {
            recordFailure(.cutOff)
            return IngestAction(shouldCloseStdin: true)
        }
        assistantCount += 1
        if assistantCount > 1 {
            recordFailure(.cutOff)
            return IngestAction(shouldCloseStdin: true)
        }
        guard let message = obj["message"] as? [String: Any] else {
            recordFailure(.failed)
            return IngestAction(shouldCloseStdin: true)
        }
        if let rawModel = message["model"], !(rawModel is NSNull) {
            guard let model = rawModel as? String else {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            if model == "<synthetic>" {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
        }
        if let rawReason = message["stop_reason"], !(rawReason is NSNull) {
            guard let reason = rawReason as? String else {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            assistantStopReason = reason
        }
        guard let content = message["content"] as? [[String: Any]] else {
            recordFailure(.failed)
            return IngestAction(shouldCloseStdin: true)
        }
        var collected = ""
        var textBlockCount = 0
        for block in content {
            guard let kind = block["type"] as? String else {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            switch kind {
            case "text":
                textBlockCount += 1
                if textBlockCount > 1 {
                    recordFailure(.cutOff)
                    return IngestAction(shouldCloseStdin: true)
                }
                guard let text = block["text"] as? String else {
                    recordFailure(.failed)
                    return IngestAction(shouldCloseStdin: true)
                }
                collected = text
            case "thinking", "redacted_thinking":
                break
            default:
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
        }
        assistantText = collected
        if sawStreamText && collected != streamedText {
            recordFailure(.cutOff)
            return IngestAction(shouldCloseStdin: true)
        }
        return IngestAction()
    }

    private mutating func ingestResult(_ obj: [String: Any]) -> IngestAction {
        resultCount += 1
        if resultCount > 1 {
            recordFailure(.cutOff)
            return IngestAction(shouldCloseStdin: true)
        }
        if let rawSubtype = obj["subtype"], !(rawSubtype is NSNull) {
            guard let subtype = rawSubtype as? String else {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            resultSubtype = subtype
        } else {
            resultSubtype = ""
        }
        if let rawIsError = obj["is_error"], !(rawIsError is NSNull) {
            guard let flag = rawIsError as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            resultIsError = flag.boolValue
        } else {
            resultIsError = resultSubtype.hasPrefix("error")
        }
        if let rawText = obj["result"], !(rawText is NSNull) {
            guard let text = rawText as? String else {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            resultText = text
        }
        if let rawStop = obj["stop_reason"], !(rawStop is NSNull) {
            guard let reason = rawStop as? String else {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            resultStopReason = reason
        }
        if let rawTerminal = obj["terminal_reason"], !(rawTerminal is NSNull) {
            guard let reason = rawTerminal as? String else {
                recordFailure(.failed)
                return IngestAction(shouldCloseStdin: true)
            }
            resultTerminalReason = reason
        }
        return IngestAction(shouldCloseStdin: true)
    }

    func finalize(exitReason: Process.TerminationReason, exitStatus: Int32,
                  hadIOError: Bool) -> Result<String, ShelfInterpretationFailure> {
        if hadIOError || exitReason != .exit || exitStatus != 0 {
            return .failure(.failed)
        }
        if let failure {
            return .failure(failure)
        }
        guard resultCount == 1 else {
            return .failure(.cutOff)
        }
        let allStopReasons = [stopReasons.first, assistantStopReason, resultStopReason].compactMap { $0 }
        if resultIsError || resultSubtype != "success" {
            if allStopReasons.contains("refusal") || resultTerminalReason == "refusal" {
                return .failure(.refused)
            }
            if allStopReasons.contains(where: { $0 == "max_tokens" || $0 == "length" })
                || resultTerminalReason == "max_tokens"
                || resultTerminalReason == "length"
                || resultSubtype == "error_max_turns" {
                return .failure(.cutOff)
            }
            return .failure(.failed)
        }
        guard messageStopCount <= 1, stopReasons.count <= 1, openBlockIndex == nil else {
            return .failure(.cutOff)
        }
        if messageStartCount > 0 && messageStopCount != 1 {
            return .failure(.cutOff)
        }
        if allStopReasons.contains("refusal") || resultTerminalReason == "refusal" {
            return .failure(.refused)
        }
        if allStopReasons.contains(where: { !Self.normalStopReasons.contains($0) }) {
            return .failure(.cutOff)
        }
        if let terminal = resultTerminalReason, !Self.normalTerminalReasons.contains(terminal) {
            return .failure(.cutOff)
        }
        guard !allStopReasons.isEmpty || resultTerminalReason != nil else {
            return .failure(.cutOff)
        }

        if sawStreamText {
            if let assistantText, assistantText != streamedText { return .failure(.cutOff) }
            if let resultText, resultText != streamedText { return .failure(.cutOff) }
            return .success(streamedText)
        }
        if let assistantText {
            if let resultText, resultText != assistantText { return .failure(.cutOff) }
            return .success(assistantText)
        }
        if let resultText {
            return .success(resultText)
        }
        return .failure(.cutOff)
    }
}

// MARK: - Raw-byte line splitter (preserves bytes for strict UTF-8 validation)

struct ClaudeShelfLineSplitter {
    enum AppendResult: Equatable {
        case lines([Data])
        case overflow
    }

    private let maxBytes: Int
    private var buffer: [UInt8] = []
    private var scanned = 0

    var hasBufferedBytes: Bool { !buffer.isEmpty }

    init(maxBytes: Int = ClaudeShelfInterpreter.defaultReplyLimit) {
        self.maxBytes = maxBytes
    }

    mutating func append(_ chunk: UnsafeRawBufferPointer) -> AppendResult {
        guard !chunk.isEmpty else { return .lines([]) }
        guard buffer.count + chunk.count <= maxBytes else {
            buffer.removeAll()
            scanned = 0
            return .overflow
        }
        buffer.append(contentsOf: chunk)
        var lines: [Data] = []
        var lineStart = 0
        buffer.withUnsafeBufferPointer { bytes in
            guard let base = bytes.baseAddress else { return }
            var searchFrom = scanned
            while searchFrom < bytes.count,
                  let hit = memchr(base + searchFrom, 0x0A, bytes.count - searchFrom) {
                let newline = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
                if let line = Self.lineData(bytes, from: lineStart, to: newline) { lines.append(line) }
                lineStart = newline + 1
                searchFrom = lineStart
            }
        }
        if lineStart > 0 { buffer.removeFirst(lineStart) }
        scanned = buffer.count
        return .lines(lines)
    }

    mutating func finish() -> Data? {
        defer {
            buffer.removeAll()
            scanned = 0
        }
        return buffer.withUnsafeBufferPointer { Self.lineData($0, from: 0, to: $0.count) }
    }

    private static func lineData(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> Data? {
        var end = end
        if end > start, bytes[end - 1] == 0x0D { end -= 1 }
        guard end > start else { return nil }
        return Data(bytes[start..<end])
    }
}
