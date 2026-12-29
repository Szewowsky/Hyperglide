import Darwin
import Foundation
import GlideCore

/// The private copies of pictures handed to forms. A page may read a chosen file only when the user saves, so a copy stays
/// until the user closes the summary. Each copy has a folder with a random name and one file under a fixed name, so neither the
/// original's name nor its folder reaches a page. A folder carries a mark that names the very folder and file made here, and
/// only those are ever removed. A name proves nothing.
struct SkillHandoverStore: Sendable {
    let root: URL
    /// Points where tests look at the disk or make the next step fail.
    var beforeCheck: (@Sendable (URL) throws -> Void)?
    var beforeWatch: (@Sendable (URL) throws -> Void)?
    /// Between the check of a file or a folder and its removal.
    var beforeRemoval: (@Sendable (URL) -> Void)?

    static var defaultRoot: URL {
        URL.applicationSupportDirectory.appending(path: "Hyperglide/Handover", directoryHint: .isDirectory)
    }

    /// A new copy, checked after it was written. The caller removes it.
    @MainActor
    func prepare(_ material: SkillImageMaterial) async throws -> SkillHandoverCopy {
        let made = try await Task.detached(priority: .userInitiated) { [self] in try write(material) }.value
        return SkillHandoverCopy(store: self, record: material.record, made: made)
    }

    /// What an app that crashed left behind. A copy that is in use, also by another Hyperglide, is locked and stays, and so
    /// does everything without the mark of a copy.
    func removeLeftovers() {
        guard let rootFD = try? SkillLibraryStore.openRootFD(at: root, allowCreate: false), rootFD >= 0 else { return }
        defer { Darwin.close(rootFD) }
        for entry in (try? SkillLibraryStore.listDirectoryEntries(dirFD: rootFD)) ?? [] {
            let name = entry.hasPrefix(Self.leaving) ? String(entry.dropFirst(Self.leaving.count)) : entry
            guard UUID(uuidString: name)?.uuidString == name,
                  let folder = try? SkillLibraryStore.openSubdirectoryFD(parentFD: rootFD, name: entry, allowCreate: false), folder >= 0 else { continue }
            defer { Darwin.close(folder) }
            guard flock(folder, LOCK_EX | LOCK_NB) == 0, let mark = Mark(on: folder), mark.folderName == name else { continue }
            _ = remove(mark, folder: folder, in: rootFD)
        }
    }

    // MARK: On the disk

    struct Made: Sendable {
        let mark: Mark
        let fileName: String
        let file: Identity
        /// Open and locked for as long as the copy lives.
        let folder: Int32
    }

    /// One file or folder, whatever it is called now. The number of the disk isn't in it, because a restart may change that.
    struct Identity: Equatable, Codable, Sendable {
        let inode: UInt64
        let bornSeconds: Int
        let bornNanoseconds: Int

        init(_ info: stat) {
            (inode, bornSeconds, bornNanoseconds) = (info.st_ino, info.st_birthtimespec.tv_sec, info.st_birthtimespec.tv_nsec)
        }
    }

    /// Kept on the folder itself, so it survives a crash. A copied or renamed folder doesn't match it any more.
    struct Mark: Equatable, Codable, Sendable {
        static let attribute = "app.hyperglide.handover"

        let folderName: String
        let folder: Identity
        /// Nil until the file is there.
        var fileName: String?
        var file: Identity?

        init(folderName: String, folder: Identity) { (self.folderName, self.folder) = (folderName, folder) }

        /// Only a mark that this store could have written. Anything else could name a file nobody here made, so nothing of it is used.
        init?(on folder: Int32) {
            var bytes = [UInt8](repeating: 0, count: 1024)
            let count = fgetxattr(folder, Self.attribute, &bytes, bytes.count, 0, 0)
            guard count > 0, let mark = try? JSONDecoder().decode(Mark.self, from: Data(bytes.prefix(count))), mark.isWhole else { return nil }
            self = mark
        }

        /// The folder has a name that is made here. The file has one of the two fixed names together with its number, or neither.
        private var isWhole: Bool {
            guard UUID(uuidString: folderName)?.uuidString == folderName else { return false }
            guard let fileName else { return file == nil }
            return file != nil && SkillHandoverStore.fileNames.contains(fileName)
        }

        func put(on folder: Int32) throws {
            let data = try JSONEncoder().encode(self)
            let isPut = data.withUnsafeBytes { fsetxattr(folder, Self.attribute, $0.baseAddress, $0.count, 0, 0) == 0 }
            guard isPut, fsync(folder) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    static func fileName(_ format: SkillImageRecord.Format) -> String { format == .png ? "thumbnail.png" : "thumbnail.jpg" }
    private static let fileNames = [fileName(.png), fileName(.jpeg)]
    /// In front of the name of something that is being removed. A crash in between leaves it for the next start.
    private static let leaving = ".removing-"

    private func write(_ material: SkillImageMaterial) throws -> Made {
        let rootFD = try SkillLibraryStore.openRootFD(at: root, allowCreate: true)
        guard rootFD >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(rootFD) }
        let folderName = UUID().uuidString, fileName = Self.fileName(material.record.format)
        guard mkdirat(rootFD, folderName, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let folder = openat(rootFD, folderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var info = stat()
        guard flock(folder, LOCK_EX | LOCK_NB) == 0, fstat(folder, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o777 == 0o700,
              Self.isEmpty(folder) else {
            Darwin.close(folder)
            throw CocoaError(.fileWriteUnknown)
        }
        var mark = Mark(folderName: folderName, folder: Identity(info))
        do {
            try mark.put(on: folder)
            let file = openat(folder, fileName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { Darwin.close(file) }
            guard fstat(file, &info) == 0 else { throw CocoaError(.fileWriteUnknown) }
            let identity = Identity(info)
            (mark.fileName, mark.file) = (fileName, identity)
            // Before the first byte, so that half a copy is known as one too.
            try mark.put(on: folder)
            try material.data.withUnsafeBytes { bytes in
                var done = 0
                while done < bytes.count {
                    let count = Darwin.write(file, bytes.baseAddress! + done, bytes.count - done)
                    if count > 0 { done += count } else if errno != EINTR { throw CocoaError(.fileWriteOutOfSpace) }
                }
            }
            // Nobody needs to write to it again, Hyperglide included.
            guard fchmod(file, 0o400) == 0, fsync(file) == 0, fsync(folder) == 0 else { throw CocoaError(.fileWriteUnknown) }
            try beforeCheck?(root.appending(path: folderName).appending(path: fileName))
            let made = Made(mark: mark, fileName: fileName, file: identity, folder: folder)
            guard isIntact(made, record: material.record) else { throw CocoaError(.fileReadCorruptFile) }
            return made
        } catch {
            _ = remove(mark, folder: folder, in: rootFD)
            Darwin.close(folder)
            throw error
        }
    }

    /// Found again by its path, as the page will find it.
    func isIntact(_ made: Made, record: SkillImageRecord) -> Bool {
        guard let rootFD = try? SkillLibraryStore.openRootFD(at: root, allowCreate: false), rootFD >= 0 else { return false }
        defer { Darwin.close(rootFD) }
        guard Self.identity(of: made.mark.folderName, isFolder: true, in: rootFD) == made.mark.folder,
              Self.identity(of: made.fileName, isFolder: false, in: made.folder) == made.file,
              let data = try? SkillLibraryStore.readRegularFileAt(dirFD: made.folder, fileName: made.fileName, maxBytes: record.byteCount) else { return false }
        return record.matches(data)
    }

    func remove(_ made: Made) -> Bool {
        guard let rootFD = try? SkillLibraryStore.openRootFD(at: root, allowCreate: false), rootFD >= 0 else { return false }
        defer { Darwin.close(rootFD) }
        return remove(made.mark, folder: made.folder, in: rootFD)
    }

    /// Removes the file and the folder that `mark` names, and nothing else. Anything put in their place stays, and so does a
    /// folder with something else in it.
    private func remove(_ mark: Mark, folder: Int32, in rootFD: Int32) -> Bool {
        var info = stat()
        guard fstat(folder, &info) == 0, Identity(info) == mark.folder, info.st_uid == getuid() else { return false }
        if let name = mark.fileName, let file = mark.file {
            _ = remove(name, file, isFolder: false, in: folder, at: root.appending(path: mark.folderName))
        }
        return Self.isEmpty(folder) && remove(mark.folderName, mark.folder, isFolder: true, in: rootFD, at: root)
    }

    /// Checked, moved aside under a name nobody else uses, and checked again, because it could have been replaced after the first
    /// look. What turns out to be somebody else's goes back.
    private func remove(_ name: String, _ identity: Identity, isFolder: Bool, in parent: Int32, at place: URL) -> Bool {
        let aside = Self.leaving + name
        // Left there by a crash in the middle of this.
        if Self.identity(of: aside, isFolder: isFolder, in: parent) != identity {
            guard Self.identity(of: name, isFolder: isFolder, in: parent) == identity else { return false }
            beforeRemoval?(place.appending(path: name))
            guard renameatx_np(parent, name, parent, aside, UInt32(RENAME_EXCL)) == 0 else { return false }
        }
        if Self.identity(of: aside, isFolder: isFolder, in: parent) == identity, unlinkat(parent, aside, isFolder ? AT_REMOVEDIR : 0) == 0 { return true }
        _ = renameatx_np(parent, aside, parent, name, UInt32(RENAME_EXCL))
        return false
    }

    /// Of a folder, or of a regular file of the current user without another name somewhere. Nil for anything else.
    private static func identity(of name: String, isFolder: Bool, in parent: Int32) -> Identity? {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_uid == getuid() else { return nil }
        let kind = info.st_mode & S_IFMT
        return (isFolder ? kind == S_IFDIR : kind == S_IFREG && info.st_nlink == 1) ? Identity(info) : nil
    }

    private static func isEmpty(_ folder: Int32) -> Bool {
        // Opened again: a listing starts where the last one of the same descriptor ended.
        let again = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard again >= 0 else { return false }
        defer { Darwin.close(again) }
        return (try? SkillLibraryStore.listDirectoryEntries(dirFD: again))?.isEmpty == true
    }
}

/// One copy, from the moment it was made until it is removed.
@MainActor
final class SkillHandoverCopy {
    let id = UUID()
    let record: SkillImageRecord
    /// For the file sheet only. It stands in no text, no message and no log.
    let url: URL
    private let store: SkillHandoverStore
    private let made: SkillHandoverStore.Made
    private var watches: [DispatchSourceFileSystemObject] = []
    private var isRemoved = false

    fileprivate init(store: SkillHandoverStore, record: SkillImageRecord, made: SkillHandoverStore.Made) {
        self.store = store
        self.record = record
        self.made = made
        url = store.root.appending(path: made.mark.folderName).appending(path: made.fileName)
    }

    deinit {
        watches.forEach { $0.cancel() }
        if !isRemoved { Darwin.close(made.folder) }
    }

    /// Reads it from the disk again.
    func isIntact() -> Bool { !isRemoved && store.isIntact(made, record: record) }

    /// A page that reads the file late would take other bytes without a word, so a change is reported, once. False when the copy
    /// already differs or nobody could watch it. Then nothing is reported and no page may get it.
    func watch(_ onChange: @escaping @MainActor () -> Void) -> Bool {
        guard watches.isEmpty, !isRemoved else { return false }
        do { try store.beforeWatch?(url) } catch { return false }
        let file = openat(made.folder, made.fileName, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC), folder = dup(made.folder)
        for descriptor in [file, folder] where descriptor >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename, .link, .attrib, .revoke],
                                                                   queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.watches.isEmpty, !self.isIntact() else { return }
                    self.endWatch()
                    onChange()
                }
            }
            source.setCancelHandler { Darwin.close(descriptor) }
            source.resume()
            watches.append(source)
        }
        // Nothing may slip in between the choice and the watch.
        guard file >= 0, folder >= 0, isIntact() else {
            endWatch()
            return false
        }
        return true
    }

    private func endWatch() {
        watches.forEach { $0.cancel() }
        watches = []
    }

    /// The original isn't touched, whatever happens here. What couldn't be removed goes at the next start.
    @discardableResult
    func remove() -> Bool {
        guard !isRemoved else { return true }
        endWatch()
        let isGone = store.remove(made)
        isRemoved = true
        Darwin.close(made.folder)
        return isGone
    }
}
