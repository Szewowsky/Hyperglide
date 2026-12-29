import Darwin
import Foundation
import GlideCore

/// A picture the user chose for a form: the original bytes, held in memory from the moment they were read. What happens to
/// the file afterwards changes nothing here, and the file itself is never written to.
struct SkillImageMaterial: Equatable, Sendable {
    enum Problem: Error, Equatable { case unreadable, tooLarge, notPNGOrJPEG }

    static let maxBytes = SkillLimits.maxTotalBytes

    let record: SkillImageRecord
    let image: SkillImage
    /// The last part of the path, for the private window only.
    let name: String

    var data: Data { image.data }

    init(data: Data, name: String) throws {
        guard data.count <= Self.maxBytes else { throw Problem.tooLarge }
        let format: SkillImageRecord.Format
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            format = .png
        } else if data.starts(with: [0xFF, 0xD8, 0xFF]) {
            format = .jpeg
        } else {
            throw Problem.notPNGOrJPEG
        }
        guard let image = SkillImage(data) else { throw Problem.notPNGOrJPEG }
        self.image = image
        self.name = name
        record = SkillImageRecord(format: format, width: image.width, height: image.height, data: data)
    }

    /// Reads one regular file and only that. A file kept only in the cloud isn't downloaded.
    static func read(_ file: URL) async throws -> SkillImageMaterial {
        try await Task.detached(priority: .userInitiated) {
            try SkillImageMaterial(data: try bytes(of: file), name: file.lastPathComponent)
        }.value
    }

    private static func bytes(of file: URL) throws -> Data {
        let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        guard file.isFileURL, policy >= 0,
              setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw Problem.unreadable }
        defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, policy) }
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Problem.unreadable }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw Problem.unreadable }
        guard info.st_size <= maxBytes else { throw Problem.tooLarge }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        data.reserveCapacity(Int(info.st_size))
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { return data }
            if count < 0 {
                if errno == EINTR { continue }
                throw Problem.unreadable
            }
            data.append(buffer, count: count)
            guard data.count <= maxBytes else { throw Problem.tooLarge }
        }
    }
}
