import Darwin
import Foundation

/// The folder a user shares with one connection for its images: its real path and what tells it from another folder that
/// later stands at the same path. Hyperglide only ever reads from it.
public struct MCPFolder: Codable, Equatable, Sendable {
    public enum Problem: Error, Equatable, Sendable {
        /// Can't be opened, or is on a disk that can't be recognized again.
        case unreadable
        /// A whole disk, the home folder or something around it, or Hyperglide's own data.
        case tooBroad
    }

    enum FileProblem: Error, Equatable {
        /// Moved, replaced or no longer readable.
        case folderChanged
        case invalidName
        case notFound
        /// A link, a special file, another disk or a file with a second name elsewhere.
        case refused
        case tooLarge
        /// Couldn't be read to the end, or changed meanwhile.
        case unreadable
        case cancelled
    }

    /// Without links.
    public let path: String
    let volume: UUID
    let inode: UInt64
    /// Nanoseconds since 1970. An inode number may be used again, together with this it isn't.
    let created: Int64

    /// What the user picked. Links on the way there are followed now and never again: `path` is where they led.
    ///
    /// - Parameters:
    ///   - home: neither it nor a folder around it can be shared.
    ///   - data: Hyperglide's own folder. Nothing in it or around it can be shared.
    public static func choose(_ url: URL, home: URL, data: URL) throws -> MCPFolder {
        guard url.isFileURL else { throw Problem.unreadable }
        let picked = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard picked >= 0 else { throw Problem.unreadable }
        defer { close(picked) }
        guard let path = realPath(of: picked), let folder = identify(picked, path: path), folder.isCurrent else { throw Problem.unreadable }
        let own = parts(path), home = parts(realPath(of: home)), data = parts(realPath(of: data))
        guard !isMountPoint(picked, path), !home.starts(with: own), !data.starts(with: own), !own.starts(with: data) else {
            throw Problem.tooBroad
        }
        return folder
    }

    /// Whether the very folder the user approved is still at its path.
    public var isCurrent: Bool {
        guard let folder = try? open() else { return false }
        close(folder)
        return true
    }

    /// The whole content of one regular file, named relative to this folder.
    ///
    /// Every folder on the way is opened from the one before it and never through a link, so nothing that is moved meanwhile
    /// leads outside. Type, size and content come from one and the same open file.
    ///
    /// - Parameter isAllowed: asked before the disk is touched, between parts of the file and at the end.
    func read(_ name: String, limit: Int, isAllowed: () -> Bool) throws -> Data {
        let names = try Self.components(name)
        guard isAllowed() else { throw FileProblem.cancelled }

        // A file kept only in the cloud fails to open instead of being downloaded.
        let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        guard policy >= 0, setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                                          IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { throw FileProblem.unreadable }
        defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, policy) }

        var folder = try open()
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0 else { throw FileProblem.folderChanged }
        let device = info.st_dev
        for name in names.dropLast() {
            let next = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw Self.problem(errno) }
            close(folder)
            folder = next
            guard fstat(folder, &info) == 0, info.st_dev == device else { throw FileProblem.refused }
        }

        // Not blocking: a pipe without a writer would wait forever.
        let file = openat(folder, names[names.count - 1], O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Self.problem(errno) }
        defer { close(file) }
        guard fstat(file, &info) == 0 else { throw FileProblem.unreadable }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_dev == device else { throw FileProblem.refused }
        guard info.st_size <= limit else { throw FileProblem.tooLarge }

        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            guard isAllowed() else { throw FileProblem.cancelled }
            let count = Darwin.read(file, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw FileProblem.unreadable }
            if count == 0 { break }
            guard data.count + count <= limit else { throw FileProblem.tooLarge }
            data.append(contentsOf: buffer[..<count])
        }
        var after = stat()
        guard fstat(file, &after) == 0, data.count == info.st_size, after.st_size == info.st_size,
              Self.nanoseconds(after.st_mtimespec) == Self.nanoseconds(info.st_mtimespec),
              Self.nanoseconds(after.st_ctimespec) == Self.nanoseconds(info.st_ctimespec) else { throw FileProblem.unreadable }
        guard isAllowed() else { throw FileProblem.cancelled }
        return data
    }

    /// Names only, one after another: nothing absolute, empty, `.` or `..`.
    private static func components(_ name: String) throws -> [String] {
        // By bytes: "/" followed by a combining mark is one character to Swift, but still a separator on the disk.
        let names = name.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard (1...1024).contains(name.utf8.count), names.count <= 16, !name.utf8.contains(0),
              names.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }) else { throw FileProblem.invalidName }
        return names
    }

    private static func problem(_ code: Int32) -> FileProblem {
        switch code {
        case ENOENT: .notFound
        case ELOOP, ENOTDIR, EOPNOTSUPP, ENXIO: .refused
        default: .unreadable
        }
    }

    // MARK: Identity

    /// No link anywhere on the path is followed, also not in the folders above.
    private func open() throws -> Int32 {
        let folder = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard folder >= 0 else { throw FileProblem.folderChanged }
        guard Self.identify(folder, path: path) == self else {
            close(folder)
            throw FileProblem.folderChanged
        }
        return folder
    }

    private static func identify(_ folder: Int32, path: String) -> MCPFolder? {
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, let volume = volume(of: folder, on: info.st_dev) else { return nil }
        return MCPFolder(path: path, volume: volume, inode: info.st_ino, created: nanoseconds(info.st_birthtimespec))
    }

    /// Device numbers change with every mount; the disk's own identifier doesn't. nil on a network disk.
    private static func volume(of folder: Int32, on device: dev_t) -> UUID? {
        var system = statfs()
        guard fstatfs(folder, &system) == 0, system.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        let mount = mountPoint(&system)
        var info = stat()
        guard stat(mount, &info) == 0, info.st_dev == device else { return nil }
        var wanted = attrlist()
        wanted.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        wanted.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_UUID)
        // The length of the answer, then the identifier.
        var answer = [UInt8](repeating: 0, count: 4 + 16)
        guard getattrlist(mount, &wanted, &answer, answer.count, 0) == 0,
              answer.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) == UInt32(answer.count) else { return nil }
        guard answer.dropFirst(4).contains(where: { $0 != 0 }) else { return nil }
        return answer.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: 4, as: uuid_t.self)) }
    }

    private static func isMountPoint(_ folder: Int32, _ path: String) -> Bool {
        var system = statfs()
        return path == "/" || fstatfs(folder, &system) != 0 || mountPoint(&system) == path
    }

    private static func mountPoint(_ system: inout statfs) -> String {
        withUnsafeBytes(of: &system.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func realPath(of folder: Int32) -> String? {
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(folder, F_GETPATH, &path) == 0 else { return nil }
        return String(bytes: path.prefix { $0 != 0 }, encoding: .utf8)
    }

    /// The path as given when there is no such folder yet.
    private static func realPath(of url: URL) -> String {
        let folder = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return url.standardizedFileURL.path }
        defer { close(folder) }
        return realPath(of: folder) ?? url.standardizedFileURL.path
    }

    private static func parts(_ path: String) -> [Substring] { path.split(separator: "/") }

    private static func nanoseconds(_ time: timespec) -> Int64 { Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec) }
}
