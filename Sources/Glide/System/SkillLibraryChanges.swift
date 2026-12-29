import Darwin
import Foundation
import GlideCore

/// Everything about one skill the user looks at before changing or removing it: all files, the local revision record and
/// the Keychain confirmation. A change goes through only while a fresh read is still equal to it.
struct SkillEditBase: Equatable, Sendable {
    let name: String
    let files: [String: Data]
    let directories: Set<String>
    let revisionData: Data?
    /// The record is well formed and belongs to this skill. Not yet a proof that anybody approved it.
    let revision: SkillRevisionRecord?
    let anchor: String?
    let isVerified: Bool

    /// The last approved record, also when the files have changed since.
    var approved: SkillRevisionRecord? { revision.flatMap { $0.combinedDigest == anchor ? $0 : nil } }
    var instruction: Data? { files[SkillLimits.instructionFileName] }
    var attachments: [String] { files.keys.filter { $0 != SkillLimits.instructionFileName }.sorted() }
}

/// Names, sizes and folders of a skill, read without opening any file.
struct SkillTree {
    struct File {
        let path: String
        /// As stored on disk, one per level.
        let components: [String]
        let byteCount: Int
    }

    var files: [File] = []
    var directories: Set<String> = []
    var issue: SkillIntegrityIssue?

    func matches(_ approved: [SkillManifestFile]) -> Bool {
        guard issue == nil, files.count == approved.count, directories == Self.parents(of: approved.map(\.path)) else { return false }
        let sizes = Dictionary(approved.map { ($0.path, $0.byteCount) }, uniquingKeysWith: { first, _ in first })
        return files.allSatisfy { sizes[$0.path] == $0.byteCount }
    }

    static func parents<Paths: Sequence>(of paths: Paths) -> Set<String> where Paths.Element == String {
        var result: Set<String> = []
        for path in paths {
            var parts = path.unicodeScalars.split(separator: "/").map(String.init).dropLast()
            while !parts.isEmpty {
                result.insert(parts.joined(separator: "/"))
                parts = parts.dropLast()
            }
        }
        return result
    }
}

/// Changing, exporting and removing an existing skill.
///
/// A change is written in full to `pending/<name>` first. The single step that decides is the Keychain value: until it is
/// replaced, `items` and `revisions` are untouched, and from then on both versions are on disk until the new one is in
/// place. When the new one can't be put in place, the Keychain value and then the change's own renames are taken back, so
/// the previous version counts again. `finishInterruptedChanges` completes or clears whatever a crash left between those steps.
/// Files are deleted only when both the file and its bytes are known. Anything else stays on disk.
extension SkillLibraryStore {
    private static let folderName = "folder"
    private static let revisionBase = "revision"
    private static var revisionName: String { "\(revisionBase).json" }
    private static let maxDepth = 32

    /// One rename made by a change, with what stood on each side afterwards. Only that exact state is taken back.
    private struct Placement {
        let source: Int32, name: String, target: Int32, newName: String
        let placed: FileIdentity
        let displaced: FileIdentity?
    }

    /// A file Hyperglide wrote or checked, told apart from another one under the same name.
    struct OwnedFile {
        let identity: FileIdentity
        let data: Data
    }

    struct OwnedTree {
        var root: FileIdentity?
        var files: [String: OwnedFile] = [:]
        var directories: Set<String> = []
    }

    private struct Folders {
        var root: Int32 = -1, items: Int32 = -1, revisions: Int32 = -1, staging: Int32 = -1, pending: Int32 = -1

        func close() {
            for fd in [pending, staging, revisions, items, root] where fd >= 0 { Darwin.close(fd) }
        }
    }

    // MARK: - Reading the current version

    func editBase(name: String) throws -> SkillEditBase {
        finishInterruptedChanges()
        let folders = try openFolders()
        defer { folders.close() }
        return try capture(name, in: folders)
    }

    /// Rechecking a trial must not recover or create anything in the library.
    func verifyTrialBase(_ base: SkillEditBase) throws {
        let folders = try openFolders(allowCreate: false)
        defer { folders.close() }
        guard folders.items >= 0, folders.revisions >= 0, try capture(base.name, in: folders) == base else {
            throw SkillLibraryError.changedUnderneath(base.name)
        }
    }

    private func capture(_ name: String, in folders: Folders) throws -> SkillEditBase {
        guard !name.isEmpty, name != ".", name != "..", !name.unicodeScalars.contains("/"), !name.unicodeScalars.contains("\0") else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry(name))
        }
        guard Self.exists(name, in: folders.items) else { throw SkillLibraryError.notFound(name) }
        let content = try Self.readFolder(name, in: folders.items)

        // A folder with a name Hyperglide never creates has no record of its own. Its look-alike neighbor may have one.
        guard (try? SkillDocument.validateName(name)) != nil else {
            return SkillEditBase(name: name, files: content.files, directories: content.tree.directories,
                                 revisionData: nil, revision: nil, anchor: nil, isVerified: false)
        }
        var revisionData: Data?
        if Self.exists("\(name).json", in: folders.revisions) {
            revisionData = try Self.readRegularFileAt(dirFD: folders.revisions, fileName: "\(name).json", maxBytes: 1_048_576)
        }
        // From the same bytes, so the record and what is compared later can't come from two versions.
        let record = revisionData.flatMap { Self.usable(Self.decodeRevision($0), for: name) }
        let anchor: String?
        switch keychain.readDigest(account: Self.keychainAccount(for: name)) {
        case .found(let digest): anchor = digest
        case .notFound: anchor = nil
        case .failed(let status): throw SkillLibraryError.integrityFailed(.keychainFailed(status))
        }
        let parses = content.files[SkillLimits.instructionFileName]
            .map { (try? SkillDocument.parse(data: $0, expectedFolderName: name)) != nil } ?? false
        let verified = parses && anchor != nil && record?.combinedDigest == anchor
            && content.tree.matches(record?.files ?? []) && content.manifest.files == record?.files
        return SkillEditBase(name: name, files: content.files, directories: content.tree.directories,
                             revisionData: revisionData, revision: record, anchor: anchor, isVerified: verified)
    }

    // MARK: - Approving a changed version

    /// Saves the reviewed `SKILL.md` and local assignments as the next revision. Every attachment is carried over byte for byte,
    /// unless an import brings its own `files` to take the place of all of them.
    /// - Parameter isAllowed: asked right before every effect. False leaves or brings back the previous version.
    @discardableResult
    func update(base: SkillEditBase, markdown: String, assignments: SkillLocalAssignments,
                files imported: [String: Data]? = nil, isAllowed: @Sendable () -> Bool = { true }) async throws -> VerifiedSkillSnapshot {
        let name = base.name
        var files = imported ?? base.files
        files[SkillLimits.instructionFileName] = Data(markdown.utf8)
        let manifest: SkillFolderManifest
        do {
            _ = try SkillDocument.parse(markdown: markdown, expectedFolderName: name)
            manifest = try SkillFolderManifest.compute(files: files.map { ($0.key, $0.value) })
        } catch let error as SkillDocumentError {
            throw SkillLibraryError.invalidDocument(error)
        }
        if base.isVerified, let current = base.revision, current.folderDigest == manifest.folderDigest,
           current.assignmentsDigest == assignments.digest() {
            throw SkillLibraryError.unchanged
        }
        let (number, overflow) = (base.revision?.revision ?? 0).addingReportingOverflow(1)
        guard !overflow else { throw SkillLibraryError.integrityFailed(.corruptRevision) }
        let record = SkillRevisionRecord(skillName: name, revision: number, manifest: manifest,
                                         assignments: assignments, approvedAt: now())
        let revisionData = try Self.encodeRevision(record)

        let folders = try openFolders()
        defer { folders.close() }
        let stagedName = "change-\(UUID().uuidString)"
        var staged = false
        var written = OwnedTree()
        var revisionID: FileIdentity?
        defer {
            if staged { discard(stagedName, in: folders.staging, written: written, revision: revisionData, revisionID: revisionID, folders: folders) }
        }
        guard Darwin.mkdirat(folders.staging, stagedName, 0o700) == 0 else { throw SkillLibraryError.writeFailed("mkdirat (\(errno))") }
        staged = true
        let container = try Self.openSubdirectoryFD(parentFD: folders.staging, name: stagedName, allowCreate: false)
        defer { Darwin.close(container) }
        try writeTree(Self.folderName, files: files, in: container, owned: &written)
        try writeNewFile(dirFD: container, name: Self.revisionName, data: revisionData, identity: &revisionID)
        guard Darwin.fsync(container) == 0, Darwin.fsync(folders.staging) == 0 else { throw SkillLibraryError.writeFailed("fsync") }

        await beforeCommitHook?(name)

        // No suspension from here on, so nothing else in the app can step in between the check and the change.
        try Self.lock(folders.root)
        try settleBeforeChange(name, in: folders)
        guard try capture(name, in: folders) == base else { throw SkillLibraryError.changedUnderneath(name) }
        guard Self.folder(Self.folderName, in: container, matches: record.files),
              usableRecord(for: name, file: Self.revisionBase, in: container) == record else {
            throw SkillLibraryError.writeFailed("staged")
        }
        guard isAllowed() else { throw SkillLibraryError.proposalWithdrawn }
        // A leftover that fits no confirmation. The user has just reviewed what counts now, but it comes back if this fails.
        var leftover: String?
        if Self.exists(name, in: folders.pending) {
            leftover = keepAside(name, from: folders.pending, folders: folders)
            guard leftover != nil else { throw SkillLibraryError.writeFailed("pending") }
        }
        func withdraw() {
            discard(name, in: folders.pending, written: written, revision: revisionData, revisionID: revisionID, folders: folders)
            if let leftover { _ = Self.move(leftover, from: folders.staging, to: folders.pending, as: name) }
        }
        guard Self.move(stagedName, from: folders.staging, to: folders.pending, as: name) else {
            if let leftover { _ = Self.move(leftover, from: folders.staging, to: folders.pending, as: name) }
            throw SkillLibraryError.writeFailed("pending")
        }
        staged = false
        guard Darwin.fsync(folders.pending) == 0, Darwin.fsync(folders.staging) == 0 else {
            withdraw()
            throw SkillLibraryError.writeFailed("fsync")
        }
        changeStep?(.prepared)

        let account = Self.keychainAccount(for: name)
        let previous = base.anchor.map(SkillKeychainResult.found) ?? .notFound
        guard isAllowed() else {
            withdraw()
            throw SkillLibraryError.proposalWithdrawn
        }
        switch changeAnchor(from: base.anchor, to: record.combinedDigest, account: account) {
        case .found(record.combinedDigest):
            break
        case .failed:
            // Nobody knows which version counts, so both stay until the Keychain can be read.
            throw SkillLibraryError.verificationPending
        case let current:
            withdraw()
            throw current == previous ? SkillLibraryError.keychainWriteFailed : .changedUnderneath(name)
        }
        changeStep?(.confirmed)

        var placements: [Placement] = []
        var isWithdrawn = false
        func mayGoOn() -> Bool {
            if !isAllowed() { isWithdrawn = true }
            return !isWithdrawn
        }
        guard mayGoOn(), install(record, name, from: container, in: folders, placements: &placements, mayGoOn: mayGoOn) else {
            // The confirmation goes back first: a crash after it still ends with the previous version.
            guard changeAnchor(from: record.combinedDigest, to: base.anchor, account: account) == previous else {
                throw SkillLibraryError.verificationPending
            }
            changeStep?(.confirmationRestored)
            guard placements.reversed().allSatisfy(Self.takeBack), (try? capture(name, in: folders)) == base else {
                throw SkillLibraryError.restoreFailed(name)
            }
            _ = Darwin.fsync(folders.items)
            _ = Darwin.fsync(folders.revisions)
            withdraw()
            throw isWithdrawn ? SkillLibraryError.proposalWithdrawn : .writeFailed("replace")
        }
        discard(name, in: folders.pending, known: base.files, revision: base.revisionData, folders: folders)
        guard let saved = try? readVerified(name: name), saved.revision == record else {
            throw SkillLibraryError.verificationPending
        }
        return saved
    }

    // MARK: - Removing

    /// Removes exactly the version the user confirmed. Returns false when some of its files had to stay in `staging`.
    /// - Parameter isAllowed: asked right before every effect, and once more before the files are deleted. False puts everything back.
    @discardableResult
    func remove(base: SkillEditBase, isAllowed: @Sendable () -> Bool = { true }) async throws -> Bool {
        let name = base.name
        let folders = try openFolders()
        defer { folders.close() }
        await beforeCommitHook?(name)

        try Self.lock(folders.root)
        try settleBeforeChange(name, in: folders)
        guard try capture(name, in: folders) == base else { throw SkillLibraryError.changedUnderneath(name) }

        let removedName = "removed-\(UUID().uuidString)"
        guard Darwin.mkdirat(folders.staging, removedName, 0o700) == 0 else { throw SkillLibraryError.deleteFailed }
        // Works only when the folder is empty, so it can't take anything along.
        defer { _ = Darwin.unlinkat(folders.staging, removedName, AT_REMOVEDIR) }
        let container = try Self.openSubdirectoryFD(parentFD: folders.staging, name: removedName, allowCreate: false)
        defer { Darwin.close(container) }

        let account = Self.keychainAccount(for: name)
        let revisionFile = "\(name).json"
        /// Puts back what was taken so far and says how that went.
        func restore(_ reason: SkillLibraryError) -> SkillLibraryError {
            let confirmed = base.anchor.map { changeAnchor(from: nil, to: $0, account: account) == .found($0) } ?? true
            var restored = true
            for (taken, folder, original) in [(Self.folderName, folders.items, name), (Self.revisionName, folders.revisions, revisionFile)]
            where Self.exists(taken, in: container) {
                if !Self.move(taken, from: container, to: folder, as: original) { restored = false }
            }
            if !restored {
                // Only a verified rollback may be retried by the ordinary recovery path. Never displace a new entry.
                if confirmed, base.isVerified,
                   (!Self.exists(Self.folderName, in: container) || !Self.exists(name, in: folders.items)),
                   (!Self.exists(Self.revisionName, in: container) || !Self.exists(revisionFile, in: folders.revisions)),
                   Self.move(removedName, from: folders.staging, to: folders.pending, as: name) {
                    _ = Darwin.fsync(folders.pending)
                    _ = Darwin.fsync(folders.staging)
                }
                return .restoreFailed(name)
            }
            return confirmed ? reason : .reapprovalNeeded(name)
        }

        guard isAllowed() else { throw SkillLibraryError.proposalWithdrawn }
        // The confirmation goes first: a crash later leaves a visible draft, never a skill that agents could still use.
        if let anchor = base.anchor {
            switch changeAnchor(from: anchor, to: nil, account: account) {
            case .notFound: break
            case .found(anchor): throw SkillLibraryError.deleteFailed
            case .found: throw SkillLibraryError.changedUnderneath(name)
            case .failed: throw restore(.deleteFailed)
            }
        }
        guard isAllowed() else { throw restore(.proposalWithdrawn) }
        // The record before the folder: a crash between the two leaves an entry the user can see and remove again.
        guard base.revisionData == nil || Self.move(revisionFile, from: folders.revisions, to: container, as: Self.revisionName) else {
            throw restore(.deleteFailed)
        }
        changeStep?(.recordTaken)
        guard isAllowed() else { throw restore(.proposalWithdrawn) }
        guard Self.move(name, from: folders.items, to: container, as: Self.folderName) else { throw restore(.deleteFailed) }

        let moved = try? Self.readFolder(Self.folderName, in: container)
        let record = Self.ownedFile(Self.revisionName, in: container, maxBytes: 1_048_576)
        guard let moved, moved.files == base.files, moved.tree.directories == base.directories, record?.data == base.revisionData else {
            throw restore(.changedUnderneath(name))
        }
        changeStep?(.folderTaken)
        guard isAllowed() else { throw restore(.proposalWithdrawn) }
        _ = Darwin.fsync(folders.items)
        _ = Darwin.fsync(folders.revisions)
        // On a disk that ignores case, a foreign `Alpha` would otherwise reach what waits for `alpha`.
        if (try? SkillDocument.validateName(name)) != nil { discard(name, in: folders.pending, folders: folders) }
        var erased = Self.removeTree(Self.folderName, in: container, owned: Self.ownedTree(Self.folderName, in: container, content: moved))
        if let record { erased = Self.removeFile(Self.revisionName, in: container, owned: record) && erased }
        return erased
    }

    // MARK: - Exporting

    /// Writes the approved Agent Skills folder, and nothing else, as a new folder inside `destination`.
    @discardableResult
    func export(name: String, expectedDigest: String, to destination: URL,
                supportsExclusiveRename: @Sendable (URL) -> Bool = {
                    (try? $0.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey]).volumeSupportsExclusiveRenaming) == true
                }) async throws -> URL {
        let snapshot = try readVerified(name: name)
        guard snapshot.revision.combinedDigest == expectedDigest else { throw SkillLibraryError.changedUnderneath(name) }
        let target = Darwin.open(destination.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard target >= 0 else { throw SkillLibraryError.exportFailed }
        defer { Darwin.close(target) }
        guard try !isInsideLibrary(target) else { throw SkillLibraryError.exportInsideLibrary }
        let resolved = destination.resolvingSymlinksInPath()
        var location = stat()
        guard stat(resolved.path, &location) == 0,
              FileIdentity(device: location.st_dev, inode: location.st_ino) == Self.identity(target),
              supportsExclusiveRename(resolved) else { throw SkillLibraryError.exportFailed }
        guard !Self.exists(name, in: target) else { throw SkillLibraryError.exportConflict(name) }

        let temporary = ".\(name)-\(UUID().uuidString).hyperglide"
        var written = OwnedTree()
        do {
            try writeTree(temporary, files: snapshot.filesByPath, in: target, owned: &written)
            await beforeCommitHook?(name)
            try publishExport(snapshot, temporary: temporary, written: written, target: target, destination: destination)
        } catch {
            if Self.exists(temporary, in: target), !Self.removeTree(temporary, in: target, owned: written) {
                throw SkillLibraryError.exportCleanupFailed
            }
            if case SkillLibraryError.writeFailed = error { throw SkillLibraryError.exportFailed }
            throw error
        }
        _ = Darwin.fsync(target)
        return destination.appending(path: name, directoryHint: .isDirectory)
    }

    private func publishExport(_ snapshot: VerifiedSkillSnapshot, temporary: String, written: OwnedTree,
                               target: Int32, destination: URL) throws {
        let name = snapshot.document.name
        // Everything again right before the copy gets its name: the approved version, the chosen place and the copy itself.
        guard try readVerified(name: name) == snapshot else { throw SkillLibraryError.changedUnderneath(name) }
        var place = stat()
        guard stat(destination.path, &place) == 0,
              FileIdentity(device: place.st_dev, inode: place.st_ino) == Self.identity(target) else { throw SkillLibraryError.exportFailed }
        guard try !isInsideLibrary(target) else { throw SkillLibraryError.exportInsideLibrary }
        guard Self.entry(temporary, in: target) == written.root,
              Self.folder(temporary, in: target, matches: snapshot.revision.files) else { throw SkillLibraryError.exportFailed }
        guard Darwin.renameatx_np(target, temporary, target, name, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? SkillLibraryError.exportConflict(name) : .exportFailed
        }
        guard Self.entry(name, in: target) == written.root, Self.folder(name, in: target, matches: snapshot.revision.files) else {
            // Swapped at the last moment. Our own folder goes back to be cleaned up, a foreign one isn't touched.
            if Self.entry(name, in: target) == written.root { _ = Self.move(name, from: target, to: target, as: temporary) }
            throw SkillLibraryError.exportFailed
        }
    }

    /// Looks at the parents without opening them, so a folder the user may enter but not list is no obstacle.
    nonisolated func isInsideLibrary(_ fd: Int32) throws -> Bool {
        let rootFD = try Self.openRootFD(at: root, allowCreate: false)
        guard rootFD >= 0 else { return false }
        defer { Darwin.close(rootFD) }
        let library = Self.identity(rootFD)
        var path = "."
        var below: FileIdentity?
        while path.utf8.count < Int(PATH_MAX), let here = Self.entry(path, in: fd) {
            if here == library { return true }
            if here == below { return false }
            below = here
            path = path == "." ? ".." : path + "/.."
        }
        throw SkillLibraryError.exportFailed
    }

    // MARK: - After an interruption

    /// Runs before every read. Does nothing unless a change was cut short.
    func finishInterruptedChanges() {
        guard let rootFD = try? Self.openRootFD(at: root, allowCreate: false), rootFD >= 0 else { return }
        defer { Darwin.close(rootFD) }
        guard let pendingFD = try? Self.openSubdirectoryFD(parentFD: rootFD, name: "pending", allowCreate: false),
              pendingFD >= 0 else { return }
        defer { Darwin.close(pendingFD) }
        let names = ((try? Self.listDirectoryEntries(dirFD: pendingFD)) ?? []).filter { (try? SkillDocument.validateName($0)) != nil }
        guard !names.isEmpty, let folders = try? openFolders() else { return }
        defer { folders.close() }
        guard (try? Self.lock(folders.root)) != nil else { return }
        for name in names { settle(name, in: folders) }
    }

    /// Puts the version confirmed in the Keychain in place and clears `pending/<name>`. While the Keychain can't be read, or
    /// no copy fits its value, everything stays where it is. Returns false when something is still waiting.
    @discardableResult
    private func settle(_ name: String, in folders: Folders) -> Bool {
        guard Self.exists(name, in: folders.pending) else { return true }
        guard let container = try? Self.openSubdirectoryFD(parentFD: folders.pending, name: name, allowCreate: false), container >= 0
        else { return false }
        defer { Darwin.close(container) }
        guard let approved = confirmedRecord(name, container: container, in: folders) else { return false }
        var placements: [Placement] = []
        guard install(approved, name, from: container, in: folders, placements: &placements) else { return false }
        discard(name, in: folders.pending, folders: folders)
        return true
    }

    /// Before a new change. The only approved folder or record may be the one waiting in `pending`. As long as the approved
    /// version can still be completed from it, nothing may move it away.
    private func settleBeforeChange(_ name: String, in folders: Folders) throws {
        guard !settle(name, in: folders),
              let container = try? Self.openSubdirectoryFD(parentFD: folders.pending, name: name, allowCreate: false), container >= 0
        else { return }
        defer { Darwin.close(container) }
        if let approved = confirmedRecord(name, container: container, in: folders),
           Self.folder(Self.folderName, in: container, matches: approved.files)
            || Self.folder(name, in: folders.items, matches: approved.files) {
            throw SkillLibraryError.restoreFailed(name)
        }
    }

    /// The record, current or waiting, that the Keychain value stands for.
    private func confirmedRecord(_ name: String, container: Int32, in folders: Folders) -> SkillRevisionRecord? {
        guard case .found(let anchor) = keychain.readDigest(account: Self.keychainAccount(for: name)) else { return nil }
        return [usableRecord(for: name, file: name, in: folders.revisions), usableRecord(for: name, file: Self.revisionBase, in: container)]
            .compactMap { $0 }.first { $0.combinedDigest == anchor }
    }

    /// Exchanges the folder and then the record. `placements` lists what was really done, also when it returns false.
    /// - Parameter mayGoOn: asked between the two. False leaves the taking back to the caller.
    private func install(_ record: SkillRevisionRecord, _ name: String, from container: Int32, in folders: Folders,
                         placements: inout [Placement], mayGoOn: () -> Bool = { true }) -> Bool {
        if !Self.folder(name, in: folders.items, matches: record.files) {
            guard Self.folder(Self.folderName, in: container, matches: record.files),
                  let done = Self.put(Self.folderName, from: container, to: folders.items, as: name) else { return false }
            placements.append(done)
        }
        changeStep?(.folderInPlace)
        guard mayGoOn() else { return false }
        if usableRecord(for: name, file: name, in: folders.revisions) != record {
            guard usableRecord(for: name, file: Self.revisionBase, in: container) == record,
                  let done = Self.put(Self.revisionName, from: container, to: folders.revisions, as: "\(name).json") else { return false }
            placements.append(done)
        }
        changeStep?(.recordInPlace)
        return Self.folder(name, in: folders.items, matches: record.files)
            && usableRecord(for: name, file: name, in: folders.revisions) == record
            && Darwin.fsync(folders.items) == 0 && Darwin.fsync(folders.revisions) == 0
    }

    /// Changes the confirmation and returns what is stored now. A reported failure may still have gone through, and only a
    /// fresh read tells.
    private func changeAnchor(from old: String?, to new: String?, account: String) -> SkillKeychainResult {
        let done: Bool
        switch (old, new) {
        case (nil, nil): done = false
        case (nil, let new?): done = keychain.addNewDigest(new, account: account) == .added
        case (let old?, nil): done = keychain.removeDigest(expected: old, account: account) == .done
        case (let old?, let new?): done = keychain.replaceDigest(new, expected: old, account: account) == .done
        }
        return done ? new.map(SkillKeychainResult.found) ?? .notFound : keychain.readDigest(account: account)
    }

    /// Deletes a working folder. Its files must be `known`, fit the record next to them, or be the very ones just `written`.
    /// Whatever isn't recognized may be the user's, so it is moved aside instead.
    private func discard(_ name: String, in parent: Int32, written: OwnedTree? = nil, known: [String: Data]? = nil,
                         revision: Data? = nil, revisionID: FileIdentity? = nil, folders: Folders) {
        guard let container = try? Self.openSubdirectoryFD(parentFD: parent, name: name, allowCreate: false), container >= 0 else { return }
        defer { Darwin.close(container) }
        let record = usableRecord(for: name, file: Self.revisionBase, in: container)
        var cleared = true
        if Self.exists(Self.folderName, in: container) {
            if let written {
                cleared = Self.removeTree(Self.folderName, in: container, owned: written)
            } else if let content = try? Self.readFolder(Self.folderName, in: container),
                      content.files == known || content.manifest.files == record?.files {
                cleared = Self.removeTree(Self.folderName, in: container,
                                          owned: Self.ownedTree(Self.folderName, in: container, content: content))
            } else {
                cleared = false
            }
        }
        // The record stays with files that couldn't be deleted, because it says what they were.
        if cleared, let file = Self.ownedFile(Self.revisionName, in: container, maxBytes: 1_048_576),
           written == nil ? (revision.map { $0 == file.data } ?? (record != nil))
                          : (revisionID == file.identity && revision == file.data) {
            _ = Self.removeFile(Self.revisionName, in: container, owned: file)
        }
        if Darwin.unlinkat(parent, name, AT_REMOVEDIR) != 0 { _ = keepAside(name, from: parent, folders: folders) }
    }

    /// Returns the new name in `staging`.
    private func keepAside(_ name: String, from parent: Int32, folders: Folders) -> String? {
        let kept = "kept-\(UUID().uuidString)"
        return Self.move(name, from: parent, to: folders.staging, as: kept) ? kept : nil
    }

    // MARK: - Helpers

    private func openFolders(allowCreate: Bool = true) throws -> Folders {
        var folders = Folders()
        do {
            folders.root = try Self.openRootFD(at: root, allowCreate: allowCreate)
            folders.items = try Self.openSubdirectoryFD(parentFD: folders.root, name: "items", allowCreate: allowCreate)
            folders.revisions = try Self.openSubdirectoryFD(parentFD: folders.root, name: "revisions", allowCreate: allowCreate)
            folders.staging = try Self.openSubdirectoryFD(parentFD: folders.root, name: "staging", allowCreate: allowCreate)
            folders.pending = try Self.openSubdirectoryFD(parentFD: folders.root, name: "pending", allowCreate: allowCreate)
            return folders
        } catch {
            folders.close()
            throw error
        }
    }

    /// Against a second copy of Hyperglide on the same library. Released when the root is closed.
    static func lock(_ rootFD: Int32) throws {
        guard flock(rootFD, LOCK_EX | LOCK_NB) == 0 else { throw SkillLibraryError.busy }
    }

    private func usableRecord(for name: String, file: String, in directory: Int32) -> SkillRevisionRecord? {
        Self.usable(loadRevision(for: file, revisionsFD: directory).record, for: name)
    }

    private static func usable(_ record: SkillRevisionRecord?, for name: String) -> SkillRevisionRecord? {
        guard let record, record.skillName == name, record.hasConsistentInternalDigests else { return nil }
        return record
    }

    private static func identity(_ fd: Int32) -> FileIdentity? {
        var info = stat()
        return Darwin.fstat(fd, &info) == 0 ? FileIdentity(device: info.st_dev, inode: info.st_ino) : nil
    }

    /// What stands under this name right now, without opening or following it.
    private static func entry(_ name: String, in directory: Int32) -> FileIdentity? {
        var info = stat()
        return Darwin.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0
            ? FileIdentity(device: info.st_dev, inode: info.st_ino) : nil
    }

    static func exists(_ name: String, in directory: Int32) -> Bool { entry(name, in: directory) != nil }

    private static func move(_ name: String, from: Int32, to: Int32, as newName: String) -> Bool {
        Darwin.renameatx_np(from, name, to, newName, UInt32(RENAME_EXCL)) == 0
    }

    /// Exchanges the two in one step when the target exists, so there is no moment without either of them.
    private static func put(_ name: String, from: Int32, to: Int32, as newName: String) -> Placement? {
        guard let placed = entry(name, in: from) else { return nil }
        let displaced = entry(newName, in: to)
        guard Darwin.renameatx_np(from, name, to, newName, UInt32(displaced == nil ? RENAME_EXCL : RENAME_SWAP)) == 0 else { return nil }
        return Placement(source: from, name: name, target: to, newName: newName, placed: placed, displaced: displaced)
    }

    private static func takeBack(_ done: Placement) -> Bool {
        guard entry(done.newName, in: done.target) == done.placed, entry(done.name, in: done.source) == done.displaced else { return false }
        return Darwin.renameatx_np(done.target, done.newName, done.source, done.name,
                                   UInt32(done.displaced == nil ? RENAME_EXCL : RENAME_SWAP)) == 0
    }

    private static func folder(_ name: String, in parent: Int32, matches approved: [SkillManifestFile]) -> Bool {
        guard let content = try? readFolder(name, in: parent) else { return false }
        return content.tree.matches(approved) && content.manifest.files == approved
    }

    private static func readFolder(_ name: String, in parent: Int32) throws
        -> (files: [String: Data], tree: SkillTree, manifest: SkillFolderManifest) {
        let folderFD = try openSubdirectoryFD(parentFD: parent, name: name, allowCreate: false)
        guard folderFD >= 0 else { throw SkillLibraryError.notFound(name) }
        defer { Darwin.close(folderFD) }
        let tree = scanTree(folderFD: folderFD)
        if let issue = tree.issue { throw SkillLibraryError.integrityFailed(issue) }
        do {
            let files = try readTree(folderFD: folderFD, tree: tree)
            return (files, tree, try SkillFolderManifest.compute(files: files.map { ($0.key, $0.value) }))
        } catch let error as SkillDocumentError {
            throw SkillLibraryError.integrityFailed(.invalidDocument(error))
        }
    }

    /// Files named `ignored` are left out entirely, also from the limits. Anything else of that name still counts.
    static func scanTree(folderFD: Int32, ignoring ignored: String? = nil, checkPermit: (() -> Bool)? = nil) -> SkillTree {
        var tree = SkillTree()
        func note(_ issue: SkillIntegrityIssue) { tree.issue = tree.issue ?? issue }
        func visit(_ directory: Int32, _ components: [String]) {
            guard components.count < maxDepth else { return note(.unsafeEntry(components.joined(separator: "/"))) }
            guard let names = try? listDirectoryEntries(dirFD: directory, checkPermit: checkPermit) else {
                return note(.unsafeEntry(components.joined(separator: "/")))
            }
            for name in names {
                guard checkPermit?() != false, tree.files.count + tree.directories.count <= 2 * SkillLimits.maxFiles else { return }
                let parts = components + [name]
                let raw = parts.joined(separator: "/")
                var info = stat()
                guard let path = try? SkillPathValidator.validateRelativePath(raw),
                      Darwin.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    note(.unsafeEntry(raw))
                    continue
                }
                switch info.st_mode & S_IFMT {
                case S_IFREG where info.st_nlink == 1 && name == ignored:
                    continue
                case S_IFREG where info.st_nlink == 1:
                    tree.files.append(.init(path: path, components: parts, byteCount: max(0, Int(info.st_size))))
                case S_IFREG:
                    note(.unsafeEntry("hardlink:\(path)"))
                case S_IFLNK:
                    note(.unsafeEntry("symlink:\(path)"))
                case S_IFDIR:
                    tree.directories.insert(path)
                    let child = Darwin.openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard child >= 0 else { note(.unsafeEntry(path)); continue }
                    visit(child, parts)
                    Darwin.close(child)
                default:
                    note(.unsafeEntry("special:\(path)"))
                }
            }
        }
        visit(folderFD, [])
        let count = max(tree.files.count, tree.directories.count)
        if count > SkillLimits.maxFiles { note(.invalidDocument(.tooManyFiles(count: count, limit: SkillLimits.maxFiles))) }
        let total = tree.files.reduce(0) { sum, file in
            let (total, overflow) = sum.addingReportingOverflow(file.byteCount)
            return overflow ? Int.max : total
        }
        if total > SkillLimits.maxTotalBytes { note(.invalidDocument(.folderTooLarge(bytes: total, limit: SkillLimits.maxTotalBytes))) }
        return tree
    }

    /// `known` holds files already read in full. They aren't opened again.
    static func readTree(folderFD: Int32, tree: SkillTree, known: [String: Data] = [:], checkPermit: (() -> Bool)? = nil) throws -> [String: Data] {
        var files: [String: Data] = [:]
        var left = SkillLimits.maxTotalBytes
        for file in tree.files {
            if checkPermit?() == false { throw CancellationError() }
            let data: Data
            if let ready = known[file.path] {
                data = ready
            } else {
                guard let name = file.components.last,
                      let parent = openDirectory(file.components.dropLast(), in: folderFD) else {
                    throw SkillLibraryError.integrityFailed(.unsafeEntry(file.path))
                }
                defer { Darwin.close(parent) }
                let limit = file.path == SkillLimits.instructionFileName ? min(left, SkillLimits.maxInstructionBytes) : left
                data = try readRegularFileAt(dirFD: parent, fileName: name, maxBytes: limit, checkPermit: checkPermit)
            }
            guard files.updateValue(data, forKey: file.path) == nil else {
                throw SkillDocumentError.pathCollision(file.path, file.path)
            }
            left -= data.count
        }
        return files
    }

    /// Opens one level at a time and never through a symlink.
    private static func openDirectory(_ components: some Sequence<String>, in folderFD: Int32) -> Int32? {
        var current = Darwin.openat(folderFD, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        for component in components where current >= 0 {
            let next = Darwin.openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(current)
            current = next
        }
        return current >= 0 ? current : nil
    }

    private static func components(_ path: String) -> [String] { path.unicodeScalars.split(separator: "/").map(String.init) }

    /// `owned` fills up as files appear, so a write that stops halfway can be cleaned up exactly.
    func writeTree(_ name: String, files: [String: Data], in parent: Int32, owned: inout OwnedTree) throws {
        guard Darwin.mkdirat(parent, name, 0o700) == 0 else { throw SkillLibraryError.writeFailed("mkdirat (\(errno))") }
        let folderFD = try Self.openSubdirectoryFD(parentFD: parent, name: name, allowCreate: false)
        defer { Darwin.close(folderFD) }
        owned.root = Self.identity(folderFD)
        owned.directories = SkillTree.parents(of: files.keys)
        let directories = owned.directories.sorted { $0.utf8.count < $1.utf8.count }
        for directory in directories {
            let parts = Self.components(directory)
            guard let holder = Self.openDirectory(parts.dropLast(), in: folderFD) else { throw SkillLibraryError.writeFailed("folder") }
            defer { Darwin.close(holder) }
            guard Darwin.mkdirat(holder, parts[parts.count - 1], 0o700) == 0 else {
                throw SkillLibraryError.writeFailed("mkdirat (\(errno))")
            }
        }
        for (path, data) in files.sorted(by: { $0.key < $1.key }) {
            let parts = Self.components(path)
            guard let holder = Self.openDirectory(parts.dropLast(), in: folderFD) else { throw SkillLibraryError.writeFailed("folder") }
            defer { Darwin.close(holder) }
            var identity: FileIdentity?
            defer { if let identity { owned.files[path] = OwnedFile(identity: identity, data: data) } }
            try writeNewFile(dirFD: holder, name: parts[parts.count - 1], data: data, identity: &identity)
        }
        for directory in directories.reversed() {
            guard let fd = Self.openDirectory(Self.components(directory), in: folderFD) else {
                throw SkillLibraryError.writeFailed("folder")
            }
            defer { Darwin.close(fd) }
            guard Darwin.fsync(fd) == 0 else { throw SkillLibraryError.writeFailed("fsync") }
        }
        guard Darwin.fsync(folderFD) == 0 else { throw SkillLibraryError.writeFailed("fsync") }
    }

    private static func ownedFile(_ name: String, in directory: Int32, maxBytes: Int) -> OwnedFile? {
        guard let identity = entry(name, in: directory),
              let data = try? readRegularFileAt(dirFD: directory, fileName: name, maxBytes: maxBytes) else { return nil }
        return OwnedFile(identity: identity, data: data)
    }

    /// Ties bytes that were just checked to the files holding them.
    private static func ownedTree(_ name: String, in parent: Int32,
                                  content: (files: [String: Data], tree: SkillTree, manifest: SkillFolderManifest)) -> OwnedTree {
        var owned = OwnedTree(directories: content.tree.directories)
        guard let folderFD = try? openSubdirectoryFD(parentFD: parent, name: name, allowCreate: false), folderFD >= 0 else { return owned }
        defer { Darwin.close(folderFD) }
        owned.root = identity(folderFD)
        for file in content.tree.files {
            guard let data = content.files[file.path], let last = file.components.last,
                  let holder = openDirectory(file.components.dropLast(), in: folderFD) else { continue }
            if let identity = entry(last, in: holder) { owned.files[file.path] = OwnedFile(identity: identity, data: data) }
            Darwin.close(holder)
        }
        return owned
    }

    /// Removes only the owned files and then empty folders. Anything else stays, together with the folder around it.
    static func removeTree(_ name: String, in parent: Int32, owned: OwnedTree) -> Bool {
        guard let folderFD = try? openSubdirectoryFD(parentFD: parent, name: name, allowCreate: false), folderFD >= 0 else { return false }
        defer { Darwin.close(folderFD) }
        guard identity(folderFD) == owned.root else { return false }
        for (path, file) in owned.files {
            let parts = components(path)
            guard let last = parts.last, let holder = openDirectory(parts.dropLast(), in: folderFD) else { continue }
            _ = removeFile(last, in: holder, owned: file)
            Darwin.close(holder)
        }
        for path in owned.directories.sorted(by: { $0.utf8.count > $1.utf8.count }) {
            let parts = components(path)
            guard let last = parts.last, let holder = openDirectory(parts.dropLast(), in: folderFD) else { continue }
            _ = Darwin.unlinkat(holder, last, AT_REMOVEDIR)
            Darwin.close(holder)
        }
        return Darwin.unlinkat(parent, name, AT_REMOVEDIR) == 0
    }

    /// Takes the file out from under its name first, so a replacement put there meanwhile is never the one deleted.
    static func removeFile(_ name: String, in directory: Int32, owned: OwnedFile) -> Bool {
        guard entry(name, in: directory) == owned.identity else { return false }
        let taken = ".\(UUID().uuidString).hyperglide"
        guard move(name, from: directory, to: directory, as: taken) else { return false }
        // A shorter file may have been edited after our write. Keep it when in doubt.
        if let now = ownedFile(taken, in: directory, maxBytes: owned.data.count), now.identity == owned.identity,
           owned.data == now.data, Darwin.unlinkat(directory, taken, 0) == 0 { return true }
        _ = move(taken, from: directory, to: directory, as: name)
        return false
    }
}
