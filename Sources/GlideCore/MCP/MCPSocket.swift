import Darwin
import Foundation

public enum MCPSocketError: Error, Equatable {
    /// `sockaddr_un` holds 103 bytes.
    case pathTooLong
    /// The folder or the socket isn't this user's own, or others may open it.
    case unsafe(String)
    /// Another copy of the app already listens.
    case alreadyRunning
    case system(String, Int32)

    static func last(_ call: String) -> MCPSocketError { .system(call, errno) }
}

/// The socket between the helper and the app: a file in a folder only this user can open.
enum MCPSocket {
    static let name = "app.sock"
    static let lockName = "app.lock"

    // MARK: The app's side

    /// Creates the folder with mode 0700, or corrects the mode of the user's own one. Refuses a link and anyone else's.
    static func prepare(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw MCPSocketError.last("mkdir") }
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw MCPSocketError.unsafe(directory.lastPathComponent) }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0 else { throw MCPSocketError.last("fstat") }
        guard info.st_uid == geteuid() else { throw MCPSocketError.unsafe(directory.lastPathComponent) }
        if info.st_mode & 0o7777 != 0o700, fchmod(folder, 0o700) != 0 { throw MCPSocketError.last("fchmod") }
    }

    /// Held for as long as the app listens and released by macOS when it ends, also after a crash. Whoever holds it may
    /// replace a socket left behind.
    static func lock(_ directory: URL) throws -> Int32 {
        let lock = open(directory.appending(path: lockName).path,
                        O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if lock >= 0 { return lock }
        throw errno == EWOULDBLOCK ? MCPSocketError.alreadyRunning : .last("lock")
    }

    /// Needs the lock. Nobody can connect before `listen`, and by then the mode is 0600.
    static func listen(in directory: URL) throws -> Int32 {
        let path = directory.appending(path: name).path
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw MCPSocketError.unsafe(name) }
            guard unlink(path) == 0 else { throw MCPSocketError.last("unlink") }
        }
        let socket = try make()
        do {
            guard try withAddress(path, { bind(socket, $0, $1) }) == 0 else { throw MCPSocketError.last("bind") }
            guard chmod(path, 0o600) == 0 else { throw MCPSocketError.last("chmod") }
            guard Darwin.listen(socket, 16) == 0 else { throw MCPSocketError.last("listen") }
            setNonBlocking(socket)
            return socket
        } catch {
            close(socket)
            throw error
        }
    }

    static func remove(in directory: URL) {
        let path = directory.appending(path: name).path
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { return }
        unlink(path)
    }

    static func accept(_ listener: Int32) -> Int32? {
        let socket = Darwin.accept(listener, nil, nil)
        guard socket >= 0 else { return nil }
        configure(socket)
        // A frame has to fit at once: the app never waits for a client that doesn't read.
        var size = Int32((MCPBridge.pendingShelfReads + 1) * MCPBridge.imageFrameLimit)
        setsockopt(socket, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        setNonBlocking(socket)
        return socket
    }

    // MARK: The helper's side

    /// nil when nobody listens. The helper never creates anything and never starts the app.
    static func connect(in directory: URL) throws -> Int32? {
        for (path, kind, mode) in [(directory.path, S_IFDIR, mode_t(0o700)),
                                   (directory.appending(path: name).path, S_IFSOCK, mode_t(0o600))] {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            guard info.st_mode & S_IFMT == kind, info.st_uid == geteuid(), info.st_mode & 0o7777 == mode else {
                throw MCPSocketError.unsafe(kind == S_IFDIR ? directory.lastPathComponent : name)
            }
        }
        return try withAddress(directory.appending(path: name).path) { address, length in
            let socket = try make()
            guard Darwin.connect(socket, address, length) == 0 else {
                close(socket)
                return nil
            }
            return socket
        }
    }

    static func setTimeout(_ seconds: TimeInterval, _ option: Int32, on socket: Int32) {
        var time = timeval(tv_sec: Int(seconds), tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, option, &time, socklen_t(MemoryLayout<timeval>.size))
    }

    // MARK: Both

    /// False when the other side is gone or doesn't read. The connection is then useless: part of a line may be out.
    static func send(_ line: Data, to socket: Int32) -> Bool {
        var line = line
        line.append(UInt8(ascii: "\n"))
        return line.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(socket, bytes.baseAddress! + sent, bytes.count - sent, 0)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }

    enum Received { case data(Data), nothingYet, end }

    static func receive(from socket: Int32) -> Received {
        var bytes = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = recv(socket, &bytes, bytes.count, 0)
            if count > 0 { return .data(Data(bytes[..<count])) }
            if count < 0, errno == EINTR { continue }
            return count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) ? .nothingYet : .end
        }
    }

    private static func make() throws -> Int32 {
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw MCPSocketError.last("socket") }
        configure(socket)
        return socket
    }

    private static func configure(_ socket: Int32) {
        _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func setNonBlocking(_ socket: Int32) {
        _ = fcntl(socket, F_SETFL, fcntl(socket, F_GETFL) | O_NONBLOCK)
    }

    private static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        // One byte stays for the closing zero.
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw MCPSocketError.pathTooLong }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}

/// Cuts a byte stream into lines.
struct MCPLineBuffer {
    struct TooLong: Error {}

    let limit: Int
    private var rest = Data()
    private var discarding = false

    init(limit: Int) { self.limit = limit }

    /// Sockets reject a bad frame. Stdio reports it once and resumes at the next newline.
    mutating func append(_ data: Data, onTooLong: () throws -> Void = { throw TooLong() }) rethrows -> [Data] {
        var lines: [Data] = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: UInt8(ascii: "\n")) ?? data.endIndex
            if !discarding {
                if rest.count + (end - start) > limit {
                    rest = Data()
                    discarding = true
                    try onTooLong()
                } else {
                    rest.append(data[start..<end])
                }
            }
            guard end < data.endIndex else { break }
            if !rest.isEmpty { lines.append(rest) }
            rest = Data()
            discarding = false
            start = end + 1
        }
        return lines
    }
}
