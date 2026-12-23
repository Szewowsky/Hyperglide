import Foundation
import os

/// A line-based connection to one `codex app-server`: Glide writes JSON-RPC lines, reads the server's.
/// `CodexTransport` opens one per request and closes it when the request ends, whatever the outcome.
protocol CodexChannel: AnyObject, Sendable {
    /// Writes one complete line (ending in a newline). Throws once the channel is closed or the process gone.
    func send(_ line: Data) throws
    /// The next line from the server; nil once it closed its output. Throws `CodexFailure.timedOut` after
    /// `timeout` without a line, and `CancellationError` when the task is cancelled or the channel closed.
    func nextLine(timeout: Duration) async throws -> Data?
    /// Ends the server (stdin closed, SIGTERM, SIGKILL after 2 s) and removes its working directory.
    /// Idempotent; safe from any thread, also while `nextLine` is waiting.
    func close()
    /// Like `close()`, with another time between SIGTERM and SIGKILL.
    func close(killAfter seconds: TimeInterval)
}

extension CodexChannel {
    func close(killAfter seconds: TimeInterval) { close() }
}

/// Opens channels: the real process, or a scripted fake in tests.
protocol CodexLauncher: Sendable {
    func launch() throws -> CodexChannel
}

/// Lines received from the server, waiting to be read. Thread-safe; at most one reader.
final class CodexLineQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [Data] = []
    private var ended = false
    private var endError: Error?
    private var waiter: (id: UInt64, continuation: CheckedContinuation<Data?, Error>)?
    private var nextWaiterID: UInt64 = 0

    func push(_ line: Data) {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.continuation.resume(returning: line)
            return
        }
        buffer.append(line)
        lock.unlock()
    }

    /// No more lines: a waiting and every later read gets nil (end of output) or `error`. Buffered lines are
    /// still read first, except after an error (a closed channel or a cancellation drops them).
    func finish(error: Error? = nil) {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        endError = error
        if error != nil { buffer.removeAll() }
        let waiting = waiter
        waiter = nil
        lock.unlock()
        if let waiting {
            if let error { waiting.continuation.resume(throwing: error) } else { waiting.continuation.resume(returning: nil) }
        }
    }

    func next(timeout: Duration) async throws -> Data? {
        try Task.checkCancellation()
        let id = allocateWaiterID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                lock.lock()
                if !buffer.isEmpty {
                    let line = buffer.removeFirst()
                    lock.unlock()
                    continuation.resume(returning: line)
                    return
                }
                if ended {
                    let error = endError
                    lock.unlock()
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: nil) }
                    return
                }
                waiter = (id, continuation)
                lock.unlock()
                // A cancellation that came before the wait was registered found nothing to end.
                if Task.isCancelled {
                    expire(id, error: CancellationError())
                    return
                }
                let seconds = Int((Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18).rounded(.up))
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .nanoseconds(Self.nanoseconds(timeout))) { [weak self] in
                    self?.expire(id, error: CodexFailure.timedOut(seconds: seconds))
                }
            }
        } onCancel: {
            expire(id, error: CancellationError())
        }
    }

    private func allocateWaiterID() -> UInt64 {
        lock.withLock {
            nextWaiterID += 1
            return nextWaiterID
        }
    }

    /// Ends the wait `id` with `error`, if it is still the one waiting.
    private func expire(_ id: UInt64, error: Error) {
        lock.lock()
        guard let waiting = waiter, waiting.id == id else { lock.unlock(); return }
        waiter = nil
        lock.unlock()
        waiting.continuation.resume(throwing: error)
    }

    private static func nanoseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        let total = Double(parts.seconds) * 1e9 + Double(parts.attoseconds) / 1e9
        return Int(min(max(total, 0), Double(Int.max / 2)))
    }
}

/// Splits a byte stream into lines (without the newline). A line longer than `maxLineBytes` is an error.
struct CodexLineSplitter {
    var maxLineBytes = 64 * 1024 * 1024
    private var pending = Data()

    init(maxLineBytes: Int = 64 * 1024 * 1024) {
        self.maxLineBytes = maxLineBytes
    }

    /// The complete lines in `chunk` (and what was pending); throws when a line grows past the limit.
    mutating func push(_ chunk: UnsafeRawBufferPointer) throws -> [Data] {
        var lines: [Data] = []
        var start = chunk.startIndex
        for index in chunk.indices where chunk[index] == 0x0A {
            pending.append(contentsOf: UnsafeRawBufferPointer(rebasing: chunk[start..<index]))
            if !pending.isEmpty { lines.append(pending) }
            pending = Data()
            start = index + 1
        }
        if start < chunk.endIndex { pending.append(contentsOf: UnsafeRawBufferPointer(rebasing: chunk[start..<chunk.endIndex])) }
        if pending.count > maxLineBytes {
            pending = Data()
            throw CodexFailure.protocolError("line too long")
        }
        return lines
    }
}

private let codexIgnoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()
private let codexLog = Logger(subsystem: "app.hyperglide", category: "codex")

/// Launches `codex app-server` (see `CodexAppServer.launchArguments`) in a fresh, private, empty working
/// directory. stderr is discarded: nothing the server prints is kept or logged.
struct CodexProcessLauncher: CodexLauncher {
    /// nil = `CodexAppServer.locateForLaunch()` at every launch.
    var executable: String?

    func launch() throws -> CodexChannel {
        guard let executable = try executable ?? CodexAppServer.locateForLaunch() else { throw CodexFailure.notInstalled }
        return try CodexProcessChannel(executable: executable)
    }
}

final class CodexProcessChannel: CodexChannel, @unchecked Sendable {
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let queue = CodexLineQueue()
    /// Guards `closed`; never held during a write.
    private let stateLock = NSLock()
    /// Serializes writes and closing stdin.
    private let writeLock = NSLock()
    private var closed = false
    let workDirectory: URL

    init(executable: String) throws {
        _ = codexIgnoreSIGPIPE
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-codex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = CodexAppServer.launchArguments()
        process.currentDirectoryURL = workDirectory
        process.environment = CodexAppServer.environment(base: ProcessInfo.processInfo.environment)
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        let queue = self.queue
        let output = stdout.fileHandleForReading
        do {
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: workDirectory)
            throw CodexFailure.launchFailed(String(describing: type(of: error)))
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var splitter = CodexLineSplitter()
            var failure: Error?
            ClaudePipeReading.readUntilEOF(output) { chunk in
                guard failure == nil else { return }
                do {
                    for line in try splitter.push(chunk) { queue.push(line) }
                } catch {
                    failure = error
                }
            }
            queue.finish(error: failure)
        }
    }

    deinit {
        close()
    }

    func send(_ line: Data) throws {
        guard !stateLock.withLock({ closed }), process.isRunning else { throw CodexFailure.processExited }
        try writeLock.withLock {
            guard !stateLock.withLock({ closed }) else { throw CodexFailure.processExited }
            do {
                try stdin.fileHandleForWriting.write(contentsOf: line)
            } catch {
                throw CodexFailure.processExited
            }
        }
    }

    func nextLine(timeout: Duration) async throws -> Data? {
        try await queue.next(timeout: timeout)
    }

    /// Ends the process first: that also unblocks a write waiting on a full pipe (it fails with EPIPE), so
    /// closing never waits for a large clip to be written.
    func close() { close(killAfter: 2) }

    func close(killAfter seconds: TimeInterval) {
        let first = stateLock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        guard first else { return }
        queue.finish(error: CancellationError())
        if process.isRunning {
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [process] in
                if process.isRunning {
                    codexLog.info("codex app-server ignored SIGTERM; killing it")
                    kill(pid, SIGKILL)
                }
            }
        }
        writeLock.withLock { try? stdin.fileHandleForWriting.close() }
        try? FileManager.default.removeItem(at: workDirectory)
    }
}
