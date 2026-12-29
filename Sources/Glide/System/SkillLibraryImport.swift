import Darwin
import Foundation
import GlideCore

/// A folder the user picked, read once and held in memory. The review shows these bytes and the library saves these bytes,
/// so nothing that happens to the folder afterwards matters. The folder itself is never written to.
struct SkillImport: Equatable, Sendable {
    let name: String
    /// Every file, by its normalized path, `SKILL.md` included.
    let files: [String: Data]
    /// A skill consists of files, so these aren't taken over. The review names them.
    let emptyFolders: [String]
    /// The skill of the same name already in the library. Approving replaces exactly this version.
    let existing: SkillEditBase?

    var instruction: Data { files[SkillLimits.instructionFileName] ?? Data() }

    /// The approved revision that already holds the very same files.
    var identicalRevision: Int? {
        guard let existing, existing.isVerified, existing.files == files else { return nil }
        return existing.revision?.revision
    }

    /// Names that would meet on a disk that ignores case are refused, also between a file and a folder.
    static func validate(files: some Sequence<String>, directories: some Sequence<String>) throws {
        _ = try SkillPathValidator.validateUniquePaths(Array(files) + Array(directories))
    }
}

/// Reading somebody else's skill folder. Opens regular files only, never through a link, and runs nothing.
extension SkillLibraryStore {
    /// Changes nothing in the library. The result is a proposal until the user approves it.
    func readImport(from folder: URL) async throws -> SkillImport {
        // A slow disk must not hold up the library.
        let read = try await Task.detached(priority: .userInitiated) { [self] in try readOutsideFolder(folder) }.value
        return SkillImport(name: read.name, files: read.files, emptyFolders: read.emptyFolders, existing: try currentVersion(of: read.name))
    }

    /// Saves the reviewed bytes: a new skill, or the next revision of the one that was there when the folder was read.
    @discardableResult
    func approve(_ source: SkillImport, markdown: String, assignments: SkillLocalAssignments) async throws -> VerifiedSkillSnapshot {
        if let existing = source.existing {
            return try await update(base: existing, markdown: markdown, assignments: assignments, files: source.files)
        }
        do { _ = try SkillDocument.parse(markdown: markdown, expectedFolderName: source.name) }
        catch let error as SkillDocumentError { throw SkillLibraryError.invalidDocument(error) }
        return try await approve(markdown: markdown, attachments: source.files, assignments: assignments)
    }

    func currentVersion(of name: String) throws -> SkillEditBase? {
        finishInterruptedChanges()
        let rootFD = try Self.openRootFD(at: root, allowCreate: false)
        guard rootFD >= 0 else { return nil }
        defer { Darwin.close(rootFD) }
        let itemsFD = try Self.openSubdirectoryFD(parentFD: rootFD, name: "items", allowCreate: false)
        guard itemsFD >= 0 else { return nil }
        defer { Darwin.close(itemsFD) }
        let key = SkillDocument.normalizedCollisionKey(name)
        let names = try Self.listDirectoryEntries(dirFD: itemsFD).filter { SkillDocument.normalizedCollisionKey($0) == key }
        if let other = names.first(where: { $0 != name }) { throw SkillLibraryError.nameConflict(existingName: other) }
        guard !names.isEmpty else { return nil }
        do {
            return try editBase(name: name)
        } catch SkillLibraryError.integrityFailed(let issue) {
            if case .keychainFailed = issue { throw SkillLibraryError.integrityFailed(issue) }
            // What is there can't be read in full, so nobody could say what the import would replace.
            throw SkillLibraryError.nameConflict(existingName: name)
        }
    }

    private nonisolated func readOutsideFolder(_ folder: URL) throws -> (name: String, files: [String: Data], emptyFolders: [String]) {
        // Files kept only in the cloud fail to open instead of being downloaded.
        let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        let chosen = folder.lastPathComponent
        guard folder.isFileURL, policy >= 0,
              setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw SkillLibraryError.importUnreadable(chosen) }
        defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, policy) }

        let fd = try Self.openRootFD(at: folder, allowCreate: false, forImport: true)
        guard fd >= 0 else { throw SkillLibraryError.importUnreadable(chosen) }
        defer { Darwin.close(fd) }
        let inside: Bool
        do { inside = try isInsideLibrary(fd) } catch { throw SkillLibraryError.importUnreadable(chosen) }
        guard !inside else { throw SkillLibraryError.exportInsideLibrary }
        // First of all, so a wrong choice such as the home folder isn't walked through.
        var instructionInfo = stat()
        guard fstatat(fd, SkillLimits.instructionFileName, &instructionInfo, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { throw SkillLibraryError.importMissingInstruction }
            throw SkillLibraryError.importUnreadable(SkillLimits.instructionFileName)
        }

        // How Finder shows a folder is no part of a skill.
        let tree = Self.scanTree(folderFD: fd, ignoring: ".DS_Store")
        if let issue = tree.issue { throw Self.importRefusal(issue) }
        do {
            try SkillImport.validate(files: tree.files.map(\.path), directories: tree.directories)
            let files = try Self.readTree(folderFD: fd, tree: tree)
            _ = try SkillFolderManifest.compute(files: files.map { ($0.key, $0.value) })
            guard let instruction = files[SkillLimits.instructionFileName] else { throw SkillLibraryError.importMissingInstruction }
            // The name on disk, however the path was spelled.
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let real = fcntl(fd, F_GETPATH, &path) == 0 ? URL(fileURLWithPath: String(cString: path)).lastPathComponent : chosen
            let document = try SkillDocument.parse(data: instruction, expectedFolderName: real)
            let empty = tree.directories.subtracting(SkillTree.parents(of: files.keys)).sorted()
            return (document.name, files, empty)
        } catch let error as SkillDocumentError {
            throw SkillLibraryError.invalidDocument(error)
        } catch SkillLibraryError.integrityFailed(let issue) {
            throw Self.importRefusal(issue)
        }
    }

    /// Links, hard links and special files keep their own message. Any other entry simply couldn't be read.
    private static func importRefusal(_ issue: SkillIntegrityIssue) -> SkillLibraryError {
        guard case .unsafeEntry(let entry) = issue else {
            if case .invalidDocument(let error) = issue { return .invalidDocument(error) }
            return .integrityFailed(issue)
        }
        for prefix in ["symlink:", "hardlink:", "special:"] where entry.hasPrefix(prefix) {
            return .integrityFailed(.unsafeEntry(String(entry.dropFirst(prefix.count))))
        }
        if (try? SkillPathValidator.validateRelativePath(entry)) == nil { return .invalidDocument(.invalidRelativePath(entry)) }
        return .importUnreadable(entry)
    }
}
