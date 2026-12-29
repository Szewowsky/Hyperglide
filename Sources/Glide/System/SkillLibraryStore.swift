import Darwin
import Foundation
import GlideCore
import Security

/// Outcome of reading a skill's integrity digest from Keychain.
enum SkillKeychainResult: Equatable, Sendable {
    case found(String)
    case notFound
    case failed(OSStatus)
}

/// Outcome of adding a new skill integrity digest (never overwrites an existing entry).
enum SkillKeychainAddResult: Equatable, Sendable {
    case added
    case duplicate
    case failed(OSStatus)
}

/// Outcome of replacing or removing the confirmation of an existing skill.
enum SkillKeychainChangeResult: Equatable, Sendable {
    case done
    /// The stored value isn't the one the user reviewed. Nothing was changed.
    case mismatch
    case failed(OSStatus)
}

/// Keychain storage strictly for skill folder + local assignment integrity digests.
/// Tests inject an in-memory fake so no real Keychain items are ever read or written.
protocol SkillIntegrityKeychain: Sendable {
    func readDigest(account: String) -> SkillKeychainResult
    func addNewDigest(_ digest: String, account: String) -> SkillKeychainAddResult
    /// Replaces the value in one step, only while it still equals `expected`.
    func replaceDigest(_ digest: String, expected: String, account: String) -> SkillKeychainChangeResult
    /// Removes the value only while it still equals `expected`.
    func removeDigest(expected: String, account: String) -> SkillKeychainChangeResult
}

/// Production Keychain backend (local-only, never synced to iCloud).
/// A new skill only ever adds its anchor. An anchor is replaced or removed solely against the value that was reviewed.
struct KeychainSkillIntegrityStore: SkillIntegrityKeychain, @unchecked Sendable {
    static let service = "app.hyperglide.mac.skills"

    let calls: SecItemCalls

    init(calls: SecItemCalls = SecItemCalls()) {
        self.calls = calls
    }

    func readDigest(account: String) -> SkillKeychainResult {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = calls.copyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let digest = String(data: data, encoding: .utf8), !digest.isEmpty else {
                return .failed(errSecDecode)
            }
            return .found(digest)
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed(status)
        }
    }

    func addNewDigest(_ digest: String, account: String) -> SkillKeychainAddResult {
        guard !digest.isEmpty else { return .failed(errSecParam) }
        var item = baseQuery(account: account)
        item[kSecValueData as String] = Data(digest.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = calls.add(item as CFDictionary)
        switch status {
        case errSecSuccess:
            return .added
        case errSecDuplicateItem:
            return .duplicate
        default:
            return .failed(status)
        }
    }

    func replaceDigest(_ digest: String, expected: String, account: String) -> SkillKeychainChangeResult {
        guard !digest.isEmpty else { return .failed(errSecParam) }
        if let refusal = refusal(expected: expected, account: account) { return refusal }
        let status = calls.update(baseQuery(account: account) as CFDictionary,
                                  [kSecValueData as String: Data(digest.utf8)] as CFDictionary)
        return status == errSecSuccess ? .done : .failed(status)
    }

    func removeDigest(expected: String, account: String) -> SkillKeychainChangeResult {
        if let refusal = refusal(expected: expected, account: account) { return refusal }
        let status = calls.delete(baseQuery(account: account) as CFDictionary)
        return status == errSecSuccess ? .done : .failed(status)
    }

    private func refusal(expected: String, account: String) -> SkillKeychainChangeResult? {
        switch readDigest(account: account) {
        case .found(let current): current == expected ? nil : .mismatch
        case .notFound: .mismatch
        case .failed(let status): .failed(status)
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }
}

/// No-op keychain used for offscreen snapshots so they never trigger macOS Keychain prompts.
struct DisabledSkillIntegrityKeychain: SkillIntegrityKeychain {
    func readDigest(account: String) -> SkillKeychainResult { .notFound }
    func addNewDigest(_ digest: String, account: String) -> SkillKeychainAddResult { .failed(errSecNotAvailable) }
    func replaceDigest(_ digest: String, expected: String, account: String) -> SkillKeychainChangeResult { .failed(errSecNotAvailable) }
    func removeDigest(expected: String, account: String) -> SkillKeychainChangeResult { .failed(errSecNotAvailable) }
}

/// Reason why a skill folder cannot be treated as a verified approved version.
enum SkillIntegrityIssue: Equatable, Sendable {
    case invalidDocument(SkillDocumentError)
    case unsafeEntry(String)
    case missingRevision
    case corruptRevision
    case keychainMissing
    case keychainFailed(OSStatus)
    case digestMismatch
}

enum SkillVerificationStatus: Equatable, Sendable {
    case verified
    case draft(SkillIntegrityIssue)

    var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }
}

/// Verified immutable snapshot of a skill's exact checked bytes, reused throughout reads/tasks.
struct VerifiedSkillSnapshot: Equatable, Sendable {
    let document: SkillDocument
    let revision: SkillRevisionRecord
    let filesByPath: [String: Data]
}

/// Single entry returned by `SkillLibraryStore.list()`.
/// When `status` is `.draft`, `snapshot` is nil so callers cannot accidentally treat unverified bytes as approved.
struct SkillLibraryEntry: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let description: String
    let author: String
    let status: SkillVerificationStatus
    let revision: Int?
    let approvedAt: Date?
    let combinedDigest: String?
    let assignments: SkillLocalAssignments
    let fileList: [SkillManifestFile]
    let document: SkillDocument?
    let rawMarkdown: String
    let snapshot: VerifiedSkillSnapshot?

    var isVerified: Bool { status.isVerified }

    func matches(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return name.localizedStandardContains(trimmed)
            || description.localizedStandardContains(trimmed)
            || ("/" + name).localizedStandardContains(trimmed)
    }
}

enum SkillLibraryError: Error, Equatable, Sendable {
    case invalidDocument(SkillDocumentError)
    case nameConflict(existingName: String)
    case notFound(String)
    case integrityFailed(SkillIntegrityIssue)
    case writeFailed(String)
    case keychainWriteFailed
    case verificationPending
    /// A change didn't finish and its files couldn't be put back. Every copy is still on this Mac.
    case restoreFailed(String)
    /// The files are in place, but their confirmation is gone and couldn't be put back.
    case reapprovalNeeded(String)
    /// The version on disk or its confirmation is no longer the one the user looked at.
    case changedUnderneath(String)
    case unchanged
    case busy
    case deleteFailed
    case exportConflict(String)
    case exportInsideLibrary
    case exportFailed
    case exportCleanupFailed
    case importMissingInstruction
    /// The agent whose proposal this was may not change skills any more, or took it back. Nothing was changed.
    case proposalWithdrawn
    /// A file or folder of the import that couldn't be read. Nothing was taken over.
    case importUnreadable(String)
}

/// Points between the steps of a change, where tests look at the disk or make the next step fail.
enum SkillChangeStep: String, CaseIterable, Sendable {
    case prepared, confirmed, folderInPlace, recordInPlace, confirmationRestored, recordTaken, folderTaken
}

/// Isolated local Hyperglide skills library in Application Support (`Hyperglide/Skills`).
/// - Never scans directories outside `root` or reads symlinked parents/entries or hard links.
/// - `approve` only creates brand-new revision-1 skills using `RENAME_EXCL` and add-only Keychain writes.
/// - Changing, exporting and removing an existing skill live in `SkillLibraryChanges.swift`.
/// - Files are read in full only when their names and sizes match the approved list, or when the user opens a review.
actor SkillLibraryStore {
    let root: URL
    /// What agents propose. The user decides about each in the library window.
    nonisolated let inbox = SkillProposalInbox()
    /// For telling agents, and hearing from them, which version they read.
    let versionKey = MCPSkillVersionKey()

    let keychain: any SkillIntegrityKeychain
    let now: @Sendable () -> Date
    let beforeSync: (@Sendable (String) throws -> Void)?
    let writeBytes: @Sendable (Int32, UnsafeRawPointer, Int) -> Int
    let beforeCommitHook: (@Sendable (String) async -> Void)?
    let changeStep: (@Sendable (SkillChangeStep) -> Void)?

    struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    static var defaultRoot: URL {
        URL.applicationSupportDirectory.appending(path: "Hyperglide/Skills", directoryHint: .isDirectory)
    }

    init(
        root: URL = SkillLibraryStore.defaultRoot,
        keychain: any SkillIntegrityKeychain = KeychainSkillIntegrityStore(),
        now: @escaping @Sendable () -> Date = { Date() },
        beforeSync: (@Sendable (String) throws -> Void)? = nil,
        beforeCommitHook: (@Sendable (String) async -> Void)? = nil,
        changeStep: (@Sendable (SkillChangeStep) -> Void)? = nil,
        writeBytes: @escaping @Sendable (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) }
    ) {
        self.root = root
        self.keychain = keychain
        self.now = now
        self.beforeSync = beforeSync
        self.beforeCommitHook = beforeCommitHook
        self.changeStep = changeStep
        self.writeBytes = writeBytes
    }

    /// Reads and verifies every skill folder strictly inside `itemsDirectory` using directory descriptors.
    /// Never scans any directory outside `root`.
    func list() throws -> [SkillLibraryEntry] {
        finishInterruptedChanges()
        let rootFD = try Self.openRootFD(at: root, allowCreate: false)
        guard rootFD >= 0 else { return [] }
        defer { Darwin.close(rootFD) }

        let itemsFD = try Self.openSubdirectoryFD(parentFD: rootFD, name: "items", allowCreate: false)
        guard itemsFD >= 0 else { return [] }
        defer { Darwin.close(itemsFD) }

        let revisionsFD = try Self.openSubdirectoryFD(parentFD: rootFD, name: "revisions", allowCreate: false)
        defer { if revisionsFD >= 0 { Darwin.close(revisionsFD) } }

        let names = try Self.listDirectoryEntries(dirFD: itemsFD)
        var entries: [SkillLibraryEntry] = []
        for folderName in names where folderName != ".DS_Store" {
            entries.append(readEntry(folderName: folderName, itemsFD: itemsFD, revisionsFD: revisionsFD))
        }
        return entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Returns only verified skills (safe for agents / future MCP). Unverified drafts are hidden.
    func verifiedSkills() throws -> [VerifiedSkillSnapshot] {
        try list().compactMap(\.snapshot)
    }

    /// Reads one skill after performing full parent-path, symlink, hardlink, manifest, revision, and Keychain checks.
    func readVerified(name: String) throws -> VerifiedSkillSnapshot {
        try SkillDocument.validateName(name)
        finishInterruptedChanges()
        let rootFD = try Self.openRootFD(at: root, allowCreate: false)
        guard rootFD >= 0 else { throw SkillLibraryError.notFound(name) }
        defer { Darwin.close(rootFD) }

        let itemsFD = try Self.openSubdirectoryFD(parentFD: rootFD, name: "items", allowCreate: false)
        guard itemsFD >= 0 else { throw SkillLibraryError.notFound(name) }
        defer { Darwin.close(itemsFD) }

        var folderStat = stat()
        guard Darwin.fstatat(itemsFD, name, &folderStat, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT || errno == ENOTDIR {
                throw SkillLibraryError.notFound(name)
            }
            throw SkillLibraryError.integrityFailed(.unsafeEntry(name))
        }

        let revisionsFD = try Self.openSubdirectoryFD(parentFD: rootFD, name: "revisions", allowCreate: false)
        defer { if revisionsFD >= 0 { Darwin.close(revisionsFD) } }

        let entry = readEntry(folderName: name, itemsFD: itemsFD, revisionsFD: revisionsFD)
        guard let snapshot = entry.snapshot else {
            if case .draft(let issue) = entry.status {
                throw SkillLibraryError.integrityFailed(issue)
            }
            throw SkillLibraryError.integrityFailed(.digestMismatch)
        }
        return snapshot
    }

    /// Approves and writes a brand-new standard `SKILL.md` (revision 1), with any imported attachments, into the isolated library.
    /// Never overwrites or deletes existing skills, revisions, or Keychain entries.
    /// Refuses conflicts on matching names (case-insensitive / NFC), stale revisions, existing/failed Keychain,
    /// directory listing failures, or races (`RENAME_EXCL` and add-only Keychain).
    /// - Parameter isAllowed: asked right before every effect. False takes back what was done so far.
    @discardableResult
    func approve(
        markdown: String,
        attachments: [String: Data] = [:],
        author: String = SkillRevisionRecord.localAuthor,
        assignments: SkillLocalAssignments = .empty,
        isAllowed: @Sendable () -> Bool = { true }
    ) async throws -> VerifiedSkillSnapshot {
        let document: SkillDocument
        do {
            document = try SkillDocument.parse(markdown: markdown)
        } catch let error as SkillDocumentError {
            throw SkillLibraryError.invalidDocument(error)
        }

        let name = document.name
        let revFileName = "\(name).json"
        let account = Self.keychainAccount(for: name)
        let collisionKey = SkillDocument.normalizedCollisionKey(name)

        // Open/create root subdirectories safely without following symlinks in parents or children.
        let rootFD = try Self.openRootFD(at: root, allowCreate: true)
        guard rootFD >= 0 else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry("root"))
        }
        defer { Darwin.close(rootFD) }

        let itemsFD = try Self.openSubdirectoryFD(parentFD: rootFD, name: "items", allowCreate: true)
        guard itemsFD >= 0 else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry("items"))
        }
        defer { Darwin.close(itemsFD) }

        let revisionsFD = try Self.openSubdirectoryFD(parentFD: rootFD, name: "revisions", allowCreate: true)
        guard revisionsFD >= 0 else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry("revisions"))
        }
        defer { Darwin.close(revisionsFD) }

        let stagingFD = try Self.openSubdirectoryFD(parentFD: rootFD, name: "staging", allowCreate: true)
        guard stagingFD >= 0 else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry("staging"))
        }
        defer { Darwin.close(stagingFD) }

        // Check for conflicts strictly — any directory listing or Keychain read error refuses the save.
        let existingItems = try Self.listDirectoryEntries(dirFD: itemsFD)
        if let conflict = existingItems.first(where: { SkillDocument.normalizedCollisionKey($0) == collisionKey }) {
            throw SkillLibraryError.nameConflict(existingName: conflict)
        }
        let existingRevisions = try Self.listDirectoryEntries(dirFD: revisionsFD)
        for revEntry in existingRevisions {
            let base = revEntry.hasSuffix(".json") ? String(revEntry.dropLast(5)) : revEntry
            if SkillDocument.normalizedCollisionKey(base) == collisionKey {
                throw SkillLibraryError.nameConflict(existingName: base)
            }
        }
        switch keychain.readDigest(account: account) {
        case .notFound:
            break
        case .found:
            throw SkillLibraryError.nameConflict(existingName: name)
        case .failed(let status):
            throw SkillLibraryError.integrityFailed(.keychainFailed(status))
        }

        // Compute manifest from the exact bytes being committed.
        let files = attachments.merging([SkillLimits.instructionFileName: Data(markdown.utf8)]) { _, instruction in instruction }
        let manifest: SkillFolderManifest
        do {
            manifest = try SkillFolderManifest.compute(files: files.map { ($0.key, $0.value) })
        } catch let error as SkillDocumentError {
            throw SkillLibraryError.invalidDocument(error)
        }

        let revisionRecord = SkillRevisionRecord(
            skillName: name,
            revision: 1,
            manifest: manifest,
            assignments: assignments,
            approvedAt: now(),
            author: author
        )
        let revisionData = try Self.encodeRevision(revisionRecord)

        let txID = UUID().uuidString
        let stagedFolderName = "folder-\(txID)"
        let stagedRevName = "rev-\(txID).json"

        var written = OwnedTree()
        var createdRevID: FileIdentity?
        var movedFolderToItems = false
        var movedRevToRevisions = false

        defer {
            // Only remove our own staging artifacts (never anything pre-existing).
            if let createdRevID {
                _ = Self.removeFile(stagedRevName, in: stagingFD, owned: .init(identity: createdRevID, data: revisionData))
            }
            _ = Self.removeTree(stagedFolderName, in: stagingFD, owned: written)
        }

        func rollbackOwnedEntries() {
            if movedRevToRevisions {
                movedRevToRevisions = false
                if let createdRevID {
                    _ = Self.removeFile(revFileName, in: revisionsFD, owned: .init(identity: createdRevID, data: revisionData))
                }
            }
            if movedFolderToItems {
                movedFolderToItems = false
                _ = Self.removeTree(name, in: itemsFD, owned: written)
            }
        }

        // Stage folder and revision strictly via directory descriptors.
        try writeTree(stagedFolderName, files: files, in: stagingFD, owned: &written)
        try writeNewFile(dirFD: stagingFD, name: stagedRevName, data: revisionData, identity: &createdRevID)
        guard Darwin.fsync(stagingFD) == 0 else {
            throw SkillLibraryError.writeFailed("Could not sync staged files")
        }

        if let beforeCommitHook {
            await beforeCommitHook(name)
        }
        // Not while another copy of Hyperglide is changing the library. No suspension from here on.
        try Self.lock(rootFD)

        guard isAllowed() else { throw SkillLibraryError.proposalWithdrawn }
        // Commit exclusively with RENAME_EXCL so a race can never overwrite an existing skill or revision.
        guard Darwin.renameatx_np(stagingFD, stagedFolderName, itemsFD, name, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST {
                throw SkillLibraryError.nameConflict(existingName: name)
            }
            throw SkillLibraryError.writeFailed("rename folder failed (\(errno))")
        }
        movedFolderToItems = true
        changeStep?(.folderInPlace)

        guard isAllowed() else {
            rollbackOwnedEntries()
            throw SkillLibraryError.proposalWithdrawn
        }
        guard Darwin.renameatx_np(stagingFD, stagedRevName, revisionsFD, revFileName, UInt32(RENAME_EXCL)) == 0 else {
            let err = errno
            rollbackOwnedEntries()
            if err == EEXIST {
                throw SkillLibraryError.nameConflict(existingName: name)
            }
            throw SkillLibraryError.writeFailed("rename revision failed (\(err))")
        }
        movedRevToRevisions = true

        guard Darwin.fsync(itemsFD) == 0, Darwin.fsync(revisionsFD) == 0, Darwin.fsync(rootFD) == 0 else {
            rollbackOwnedEntries()
            throw SkillLibraryError.writeFailed("Could not sync library")
        }
        changeStep?(.recordInPlace)

        guard isAllowed() else {
            rollbackOwnedEntries()
            throw SkillLibraryError.proposalWithdrawn
        }
        switch keychain.addNewDigest(revisionRecord.combinedDigest, account: account) {
        case .duplicate:
            rollbackOwnedEntries()
            throw SkillLibraryError.nameConflict(existingName: name)
        case .failed:
            // The confirmation may have been saved all the same. Without its files the name would stay blocked for good.
            switch keychain.readDigest(account: account) {
            case .found(revisionRecord.combinedDigest):
                break
            case .found:
                rollbackOwnedEntries()
                throw SkillLibraryError.nameConflict(existingName: name)
            case .notFound:
                rollbackOwnedEntries()
                throw SkillLibraryError.keychainWriteFailed
            case .failed:
                throw SkillLibraryError.verificationPending
            }
        case .added:
            break
        }
        // Once the anchor exists, retain the files even if Keychain becomes unavailable during verification.
        guard let saved = try? readVerified(name: name), saved.revision == revisionRecord else {
            throw SkillLibraryError.verificationPending
        }
        return saved
    }

    static func keychainAccount(for skillName: String) -> String {
        "skill.\(SkillDocument.normalizedCollisionKey(skillName))"
    }

    // MARK: - Internal verification (descriptor-based)

    func verifiedEntries<T>(names: [String], items: Int32, revisions: Int32, checkPermit: @escaping @Sendable () -> Bool,
                            project: (VerifiedSkillSnapshot) -> T) throws -> [T] {
        // Finish all potentially blocking Keychain lookups before verifying even the first folder.
        var anchors: [(String, String)] = []
        for folder in names {
            guard checkPermit() else { throw CancellationError() }
            guard (try? SkillDocument.validateName(folder)) != nil,
                  loadRevision(for: folder, revisionsFD: revisions, checkPermit: checkPermit).record != nil else { continue }
            guard checkPermit() else { throw CancellationError() }
            switch keychain.readDigest(account: Self.keychainAccount(for: folder)) {
            case .notFound: continue
            case .failed(let status): throw SkillLibraryError.integrityFailed(.keychainFailed(status))
            case .found(let digest): anchors.append((folder, digest))
            }
        }
        var result: [T] = []
        for (folder, digest) in anchors {
            guard checkPermit() else { throw CancellationError() }
            let entry = readEntry(folderName: folder, itemsFD: items, revisionsFD: revisions,
                                  anchor: .found(digest), checkPermit: checkPermit)
            if let snapshot = entry.snapshot { result.append(project(snapshot)) }
        }
        guard checkPermit() else { throw CancellationError() }
        return result
    }

    private func readEntry(folderName: String, itemsFD: Int32, revisionsFD: Int32,
                           anchor: SkillKeychainResult? = nil, checkPermit: (() -> Bool)? = nil) -> SkillLibraryEntry {
        guard !folderName.isEmpty,
              folderName != ".",
              folderName != "..",
              !folderName.contains("/"),
              !folderName.contains("\0") else {
            return makeDraftEntry(name: folderName, revision: nil, issue: .unsafeEntry(folderName))
        }

        let folderFD = Darwin.openat(itemsFD, folderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folderFD >= 0 else {
            return makeDraftEntry(name: folderName, revision: nil, issue: .unsafeEntry(folderName))
        }
        defer { Darwin.close(folderFD) }

        // A case-insensitive volume can resolve a foreign "Alpha" to the record for "alpha".
        let rawRevision: RevisionLoadResult = (try? SkillDocument.validateName(folderName)) == nil
            ? .missing : loadRevision(for: folderName, revisionsFD: revisionsFD, checkPermit: checkPermit)
        // Names and sizes only. Nothing is opened until it matches the approved list.
        let tree = Self.scanTree(folderFD: folderFD, checkPermit: checkPermit)
        var listedFiles = tree.files.map { SkillManifestFile(path: $0.path, byteCount: $0.byteCount, sha256: "") }

        var rawMarkdown = ""
        var parsed: SkillDocument?
        func draft(_ issue: SkillIntegrityIssue) -> SkillLibraryEntry {
            makeDraftEntry(name: folderName, description: parsed?.description ?? "", revision: rawRevision.record,
                           issue: issue, files: listedFiles, document: parsed, rawMarkdown: rawMarkdown)
        }
        if let issue = tree.issue { return draft(issue) }
        guard tree.files.contains(where: { $0.path == SkillLimits.instructionFileName }) else { return draft(.invalidDocument(.emptyDocument)) }

        let skillData: Data
        let document: SkillDocument
        do {
            if let checkPermit, !checkPermit() { return draft(.unsafeEntry(folderName)) }
            skillData = try Self.readRegularFileAt(dirFD: folderFD, fileName: SkillLimits.instructionFileName,
                                                   maxBytes: SkillLimits.maxInstructionBytes, checkPermit: checkPermit)
            listedFiles = listedFiles.map {
                $0.path == SkillLimits.instructionFileName
                    ? SkillManifestFile(path: $0.path, byteCount: skillData.count, sha256: SkillFolderManifest.sha256Hex(skillData)) : $0
            }
            rawMarkdown = String(data: skillData, encoding: .utf8) ?? ""
            document = try SkillDocument.parse(data: skillData, expectedFolderName: folderName)
            parsed = document
        } catch let error as SkillDocumentError {
            return draft(.invalidDocument(error))
        } catch SkillLibraryError.integrityFailed(let issue) {
            return draft(issue)
        } catch {
            return draft(.unsafeEntry(folderName))
        }
        let revision: SkillRevisionRecord
        switch rawRevision {
        case .missing: return draft(.missingRevision)
        case .unsafe(let reason): return draft(.unsafeEntry(reason))
        case .corrupt: return draft(.corruptRevision)
        case .loaded(let saved): revision = saved
        }
        guard revision.skillName == folderName, revision.hasConsistentInternalDigests else { return draft(.corruptRevision) }
        guard tree.matches(revision.files) else { return draft(.digestMismatch) }
        let filesByPath: [String: Data]
        let manifest: SkillFolderManifest
        do {
            if let checkPermit, !checkPermit() { return draft(.unsafeEntry(folderName)) }
            // The bytes parsed above are the ones being verified and handed out. `SKILL.md` isn't read a second time.
            filesByPath = try Self.readTree(folderFD: folderFD, tree: tree, known: [SkillLimits.instructionFileName: skillData],
                                            checkPermit: checkPermit)
            manifest = try SkillFolderManifest.compute(files: filesByPath.map { ($0.key, $0.value) })
        } catch SkillLibraryError.integrityFailed(let issue) {
            return draft(issue)
        } catch {
            return draft(.digestMismatch)
        }
        guard manifest.files == revision.files, manifest.folderDigest == revision.folderDigest else { return draft(.digestMismatch) }
        if let checkPermit, !checkPermit() { return draft(.unsafeEntry(folderName)) }
        switch anchor ?? keychain.readDigest(account: Self.keychainAccount(for: folderName)) {
        case .notFound: return draft(.keychainMissing)
        case .failed(let status): return draft(.keychainFailed(status))
        case .found(let storedDigest):
            guard storedDigest == revision.combinedDigest else { return draft(.digestMismatch) }
        }
        let snapshot = VerifiedSkillSnapshot(document: document, revision: revision, filesByPath: filesByPath)
        return SkillLibraryEntry(name: document.name, description: document.description, author: revision.author,
                                 status: .verified, revision: revision.revision, approvedAt: revision.approvedAt,
                                 combinedDigest: revision.combinedDigest, assignments: revision.assignments,
                                 fileList: manifest.files, document: document, rawMarkdown: rawMarkdown, snapshot: snapshot)
    }

    private func makeDraftEntry(
        name: String,
        description: String = "",
        revision: SkillRevisionRecord?,
        issue: SkillIntegrityIssue,
        files: [SkillManifestFile] = [],
        document: SkillDocument? = nil,
        rawMarkdown: String = ""
    ) -> SkillLibraryEntry {
        SkillLibraryEntry(
            name: name,
            description: description,
            author: revision?.author ?? document?.authorDisplay ?? SkillRevisionRecord.localAuthor,
            status: .draft(issue),
            revision: revision?.revision,
            approvedAt: revision?.approvedAt,
            combinedDigest: nil,
            assignments: revision?.assignments ?? .empty,
            fileList: files,
            document: document,
            rawMarkdown: rawMarkdown,
            snapshot: nil
        )
    }

    enum RevisionLoadResult {
        case missing
        case unsafe(String)
        case corrupt
        case loaded(SkillRevisionRecord)

        var record: SkillRevisionRecord? {
            if case .loaded(let rec) = self { return rec }
            return nil
        }
    }

    func loadRevision(for name: String, revisionsFD: Int32, checkPermit: (() -> Bool)? = nil) -> RevisionLoadResult {
        guard revisionsFD >= 0, checkPermit?() != false else { return .missing }
        let fileName = "\(name).json"
        var info = stat()
        guard Darwin.fstatat(revisionsFD, fileName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? .missing : .unsafe("revision:\(fileName)")
        }
        let fileType = info.st_mode & S_IFMT
        guard fileType == S_IFREG, info.st_nlink == 1 else {
            return .unsafe(fileType == S_IFLNK ? "symlink:\(fileName)" : "hardlink:\(fileName)")
        }
        guard let data = try? Self.readRegularFileAt(dirFD: revisionsFD, fileName: fileName, maxBytes: 1_048_576, checkPermit: checkPermit) else {
            return .corrupt
        }
        return Self.decodeRevision(data).map(RevisionLoadResult.loaded) ?? .corrupt
    }

    static func decodeRevision(_ data: Data) -> SkillRevisionRecord? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SkillRevisionRecord.self, from: data)
    }

    static func encodeRevision(_ record: SkillRevisionRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(record)
    }

    // MARK: - Low-level safe descriptor helpers (openat O_NOFOLLOW | O_DIRECTORY, no hardlinks)

    /// Opens `root` component-by-component from `/` using `O_NOFOLLOW | O_DIRECTORY`.
    /// Only root-owned macOS system symlinks at depth 0 (`/var -> private/var`, `/tmp -> private/tmp`)
    /// are traversed; any other symlink in a parent directory or `root` itself is rejected.
    static func openRootFD(at rootURL: URL, allowCreate: Bool, forImport: Bool = false) throws -> Int32 {
        let path = rootURL.standardizedFileURL.path
        guard path.hasPrefix("/") else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry("root"))
        }
        let components = path.unicodeScalars.split(separator: "/").map(String.init)
        var currentFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFD >= 0 else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry("root"))
        }

        for (depth, component) in components.enumerated() {
            if component == "." || component == ".." {
                Darwin.close(currentFD)
                throw SkillLibraryError.integrityFailed(.unsafeEntry("root"))
            }
            // The picker grants access to the chosen folder. Only traversal is needed above it.
            let mode = forImport && depth < components.count - 1 ? O_SEARCH : O_RDONLY
            var nextFD = Darwin.openat(currentFD, component, mode | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if forImport, nextFD < 0, errno != ENOENT, errno != ELOOP, errno != ENOTDIR {
                Darwin.close(currentFD)
                throw SkillLibraryError.importUnreadable(rootURL.lastPathComponent)
            }
            if nextFD < 0 && (errno == ELOOP || errno == ENOTDIR) && depth == 0 && (component == "var" || component == "tmp" || component == "etc") {
                if let resolvedFD = openMacOSSystemSymlink(rootFD: currentFD, name: component) {
                    Darwin.close(currentFD)
                    currentFD = resolvedFD
                    continue
                }
            }
            if nextFD < 0 && errno == ENOENT {
                guard allowCreate else {
                    Darwin.close(currentFD)
                    return -1
                }
                if Darwin.mkdirat(currentFD, component, 0o700) != 0 && errno != EEXIST {
                    let err = errno
                    Darwin.close(currentFD)
                    throw SkillLibraryError.writeFailed("mkdirat \(component) failed (\(err))")
                }
                nextFD = Darwin.openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard nextFD >= 0 else {
                Darwin.close(currentFD)
                throw SkillLibraryError.integrityFailed(.unsafeEntry(component))
            }
            var info = stat()
            guard Darwin.fstat(nextFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                Darwin.close(currentFD)
                throw SkillLibraryError.integrityFailed(.unsafeEntry(component))
            }
            Darwin.close(currentFD)
            currentFD = nextFD
        }
        return currentFD
    }

    private static func openMacOSSystemSymlink(rootFD: Int32, name: String) -> Int32? {
        var info = stat()
        guard Darwin.fstatat(rootFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              (info.st_mode & S_IFMT) == S_IFLNK,
              info.st_uid == 0 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = Darwin.readlinkat(rootFD, name, &buffer, buffer.count - 1)
        guard length > 0 else { return nil }
        buffer[length] = 0
        let target = String(cString: buffer)
        guard target == "private/\(name)" else { return nil }

        let privateFD = Darwin.openat(rootFD, "private", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard privateFD >= 0 else { return nil }
        defer { Darwin.close(privateFD) }
        let targetFD = Darwin.openat(privateFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard targetFD >= 0 else { return nil }
        var targetInfo = stat()
        guard Darwin.fstat(targetFD, &targetInfo) == 0, (targetInfo.st_mode & S_IFMT) == S_IFDIR else {
            Darwin.close(targetFD)
            return nil
        }
        return targetFD
    }

    static func openSubdirectoryFD(parentFD: Int32, name: String, allowCreate: Bool) throws -> Int32 {
        var fd = Darwin.openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT {
            guard allowCreate else { return -1 }
            if Darwin.mkdirat(parentFD, name, 0o700) != 0 && errno != EEXIST {
                throw SkillLibraryError.writeFailed("mkdirat \(name) failed (\(errno))")
            }
            fd = Darwin.openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry(name))
        }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            Darwin.close(fd)
            throw SkillLibraryError.integrityFailed(.unsafeEntry(name))
        }
        return fd
    }

    static func listDirectoryEntries(dirFD: Int32, checkPermit: (() -> Bool)? = nil) throws -> [String] {
        let dupFD = Darwin.dup(dirFD)
        guard dupFD >= 0 else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry("dup"))
        }
        guard let dir = Darwin.fdopendir(dupFD) else {
            Darwin.close(dupFD)
            throw SkillLibraryError.integrityFailed(.unsafeEntry("fdopendir"))
        }
        defer { Darwin.closedir(dir) }

        var names: [String] = []
        while true {
            if checkPermit?() == false { throw CancellationError() }
            errno = 0
            guard let entryPtr = Darwin.readdir(dir) else {
                if errno != 0 {
                    throw SkillLibraryError.integrityFailed(.unsafeEntry("readdir"))
                }
                break
            }
            let length = Int(entryPtr.pointee.d_namlen)
            let name = withUnsafePointer(to: &entryPtr.pointee.d_name) {
                String(decoding: UnsafeRawBufferPointer(start: $0, count: length), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            names.append(name)
        }
        return names.sorted()
    }

    static func readRegularFileAt(dirFD: Int32, fileName: String, maxBytes: Int, checkPermit: (() -> Bool)? = nil) throws -> Data {
        if checkPermit?() == false { throw CancellationError() }
        let fd = Darwin.openat(dirFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry(fileName))
        }
        defer { Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry(fileName))
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry(fileName))
        }
        guard info.st_nlink == 1 else {
            throw SkillLibraryError.integrityFailed(.unsafeEntry("hardlink:\(fileName)"))
        }
        let fileSize = Int(info.st_size)
        guard fileSize >= 0, fileSize <= maxBytes else {
            if fileName == SkillLimits.instructionFileName {
                throw SkillDocumentError.instructionTooLarge(bytes: fileSize, limit: SkillLimits.maxInstructionBytes)
            }
            throw SkillDocumentError.folderTooLarge(bytes: fileSize, limit: SkillLimits.maxTotalBytes)
        }

        var data = Data()
        data.reserveCapacity(fileSize)
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            if checkPermit?() == false { throw CancellationError() }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                if data.count + count > maxBytes {
                    if fileName == SkillLimits.instructionFileName {
                        throw SkillDocumentError.instructionTooLarge(bytes: data.count + count, limit: SkillLimits.maxInstructionBytes)
                    }
                    throw SkillDocumentError.folderTooLarge(bytes: data.count + count, limit: SkillLimits.maxTotalBytes)
                }
                data.append(buffer, count: count)
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw SkillLibraryError.integrityFailed(.unsafeEntry(fileName))
            }
        }
        return data
    }

    func writeNewFile(dirFD: Int32, name: String, data: Data, identity: inout FileIdentity?) throws {
        let fd = Darwin.openat(dirFD, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw SkillLibraryError.writeFailed("openat create failed (\(errno))")
        }
        defer { Darwin.close(fd) }

        identity = Self.fileIdentity(fd: fd)
        guard let created = identity else { throw SkillLibraryError.writeFailed("fstat failed") }
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let n = writeBytes(fd, base.advanced(by: written), rawBuffer.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    let code = errno
                    // This is the one point where the length of our own incomplete write is known.
                    _ = Self.removeFile(name, in: dirFD, owned: .init(identity: created, data: data.prefix(written)))
                    throw SkillLibraryError.writeFailed("write failed (\(code))")
                }
            }
        }
        do { try beforeSync?(name) }
        catch { throw SkillLibraryError.writeFailed("Could not sync file") }
        guard Darwin.fsync(fd) == 0 else {
            throw SkillLibraryError.writeFailed("fsync failed (\(errno))")
        }
    }

    private static func fileIdentity(fd: Int32) -> FileIdentity? {
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }
}
