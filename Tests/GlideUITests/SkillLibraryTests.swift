import AppKit
import Darwin
import Security
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

/// Thread-safe in-memory fake Keychain for `SkillLibraryStore` tests. Never touches the macOS Keychain.
final class FakeSkillIntegrityKeychain: SkillIntegrityKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    var readFailure: OSStatus?
    var addFailure: OSStatus?
    var failAfterAdding = false
    /// The value is added although the call reports `addFailure`.
    var addsDespiteFailure = false
    /// Runs at the start of every read, on the thread of the reader.
    var onRead: (@Sendable () -> Void)?
    var changeFailure: OSStatus?
    /// The change goes through although the call reports `changeFailure`.
    var changesDespiteFailure = false
    /// Every read after the next change fails, as when the Keychain gets locked.
    var failsReadsAfterChange = false

    func readDigest(account: String) -> SkillKeychainResult {
        onRead?()
        lock.lock()
        defer { lock.unlock() }
        if let readFailure { return .failed(readFailure) }
        guard let value = storage[account] else { return .notFound }
        return .found(value)
    }

    func addNewDigest(_ digest: String, account: String) -> SkillKeychainAddResult {
        lock.lock()
        defer { lock.unlock() }
        if let addFailure {
            if addsDespiteFailure {
                storage[account] = digest
                if failAfterAdding { readFailure = errSecAuthFailed }
            }
            return .failed(addFailure)
        }
        if storage[account] != nil { return .duplicate }
        storage[account] = digest
        if failAfterAdding { readFailure = errSecAuthFailed }
        return .added
    }

    func replaceDigest(_ digest: String, expected: String, account: String) -> SkillKeychainChangeResult {
        change(expected: expected, account: account) { storage[account] = digest }
    }

    func removeDigest(expected: String, account: String) -> SkillKeychainChangeResult {
        change(expected: expected, account: account) { storage.removeValue(forKey: account) }
    }

    private func change(expected: String, account: String, _ apply: () -> Void) -> SkillKeychainChangeResult {
        lock.lock()
        defer { lock.unlock() }
        if let readFailure { return .failed(readFailure) }
        guard storage[account] == expected else { return .mismatch }
        if changeFailure == nil || changesDespiteFailure { apply() }
        if failsReadsAfterChange { readFailure = errSecInteractionNotAllowed }
        return changeFailure.map { .failed($0) } ?? .done
    }

    func seed(_ digest: String, account: String) {
        lock.lock()
        defer { lock.unlock() }
        storage[account] = digest
    }

    func remove(account: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: account)
    }

    func rawValue(for account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }
}

private final class TestSkillPermissions: PermissionsProviding {
    func state(_ kind: PermissionKind) -> PermissionState { .granted }
    func request(_ kind: PermissionKind) async -> PermissionState { .granted }
    func openSystemSettings(_ kind: PermissionKind) {}
    var osVersion: PermissionOSVersion { PermissionOSVersion(major: 26, minor: 0, patch: 0) }
    func accessStatus(_ kind: PermissionKind) -> PermissionAccessStatus { .granted }
}

private actor SaveGate {
    private var enteredCont: CheckedContinuation<Bool, Never>?
    private var releaseCont: CheckedContinuation<Void, Never>?
    private var didEnter = false
    private var didAbort = false
    private var didRelease = false

    func arriveAndWait() async {
        didEnter = true
        enteredCont?.resume(returning: true)
        enteredCont = nil
        if didRelease { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            releaseCont = cont
        }
    }

    func abortIfNotEntered() {
        guard !didEnter else { return }
        didAbort = true
        enteredCont?.resume(returning: false)
        enteredCont = nil
    }

    func waitUntilEntered() async -> Bool {
        if didEnter { return true }
        if didAbort { return false }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            enteredCont = cont
        }
    }

    func release() {
        didRelease = true
        releaseCont?.resume()
        releaseCont = nil
    }
}

@MainActor
final class SkillLibraryTests: XCTestCase {
    private var tempRoot: URL!
    private var libraryRoot: URL!
    private var externalAgentsRoot: URL!
    private var fakeKeychain: FakeSkillIntegrityKeychain!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var studio: GlideStudioMode!

    private let youtubeSkillMD = """
    ---
    name: "youtube-studio"
    description: "Przygotowuje tytuł, miniaturę i tagi w YouTube Studio. Użyj, gdy użytkownik chce uzupełnić dane filmu przed publikacją."
    ---

    1. Ustal, o który film i materiały chodzi. Jeśli wybór jest niejasny, zapytaj.
    2. Pokaż użytkownikowi wybrane materiały i sprawdź, czy otwarty jest właściwy film.
    3. Uzupełnij tytuł, miniaturę i tagi. Sprawdź wynik na ekranie.
    4. Pozostaw zapisanie zmian lub publikację użytkownikowi.
    """

    override func setUp() async throws {
        try await super.setUp()
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("hg-skill-test-\(UUID().uuidString)")
        libraryRoot = tempRoot.appendingPathComponent("ApplicationSupport/Hyperglide/Skills", isDirectory: true)
        externalAgentsRoot = tempRoot.appendingPathComponent("ExternalAgents/.agents/skills", isDirectory: true)
        try FileManager.default.createDirectory(at: externalAgentsRoot, withIntermediateDirectories: true)
        fakeKeychain = FakeSkillIntegrityKeychain()
        suiteName = "SkillLibraryTests.\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suiteName)
        studio = GlideStudioMode(defaults: defaults)
        AppLocalization.shared.setSelection(.polish)
    }

    override func tearDown() async throws {
        CaptureMenuVisibility.shared.stop()
        try? FileManager.default.removeItem(at: tempRoot)
        InMemoryDefaults().removePersistentDomain(forName: suiteName)
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    private func makeStore(
        root: URL? = nil,
        keychain: FakeSkillIntegrityKeychain? = nil,
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) },
        beforeSync: (@Sendable (String) throws -> Void)? = nil,
        beforeCommitHook: (@Sendable (String) async -> Void)? = nil
    ) -> SkillLibraryStore {
        SkillLibraryStore(
            root: root ?? libraryRoot,
            keychain: keychain ?? fakeKeychain,
            now: now,
            beforeSync: beforeSync,
            beforeCommitHook: beforeCommitHook
        )
    }

    // MARK: - Vertical slice: create -> review -> approve -> clear query -> announce -> restart -> search & select

    func testCreateReviewApproveRestartLocalAuthorAssignmentsAndAnnouncement() async throws {
        var announced: [String] = []
        var yieldCount = 0
        let store1 = makeStore()
        let library1 = SkillLibrary(
            store: store1,
            studioMode: studio,
            offscreen: true,
            announce: { announced.append($0) },
            yieldToPreviousApp: { yieldCount += 1 }
        )

        // Filter active before save; saving must clear it so the new skill is visible.
        library1.query = "nie-istnieje"
        library1.beginNewDraft()
        library1.draft?.name = "youtube-studio"
        library1.draft?.description = "Przygotowuje tytuł, miniaturę i tagi w YouTube Studio."
        library1.draft?.instructions = "1. Sprawdź otwarty film.\n2. Pozostaw zapis użytkownikowi."
        library1.draft?.requiredDataText = "tytuł, tagi\ntytuł, miniatura"
        library1.draft?.appsText = "Safari, Finder"

        XCTAssertTrue(library1.advanceDraftToReview())
        XCTAssertEqual(library1.draft?.step, .review)

        let saved = await library1.approveDraft()
        XCTAssertTrue(saved)
        XCTAssertNil(library1.draft)
        XCTAssertEqual(library1.query, "")
        XCTAssertEqual(library1.selectedName, "youtube-studio")
        XCTAssertEqual(library1.items.count, 1)
        XCTAssertEqual(library1.items.first?.isVerified, true)
        XCTAssertEqual(library1.items.first?.revision, 1)
        XCTAssertEqual(library1.items.first?.author, SkillRevisionRecord.localAuthor)
        XCTAssertEqual(library1.items.first?.assignments.requiredData, ["tytuł", "tagi", "miniatura"])
        XCTAssertEqual(library1.items.first?.assignments.apps, ["Safari", "Finder"])
        XCTAssertEqual(announced.count, 1)
        XCTAssertTrue(announced.first?.contains("youtube-studio") == true)

        // Constant author "local" translates dynamically per UI language.
        AppLocalization.shared.setSelection(.polish)
        XCTAssertEqual(SkillLibrary.displayAuthor("local"), "Ty (lokalnie)")
        AppLocalization.shared.setSelection(.english)
        XCTAssertEqual(SkillLibrary.displayAuthor("local"), "You (local)")
        AppLocalization.shared.setSelection(.polish)

        // Restart with brand-new store & controller pointing at the same root + keychain.
        let store2 = makeStore()
        let library2 = SkillLibrary(store: store2, studioMode: studio, offscreen: true)
        await library2.reload()
        XCTAssertEqual(library2.items.count, 1)
        XCTAssertEqual(library2.items.first?.name, "youtube-studio")
        XCTAssertEqual(library2.items.first?.isVerified, true)
        XCTAssertNotNil(library2.items.first?.snapshot)
        XCTAssertEqual(library2.items.first?.assignments.requiredData, ["tytuł", "tagi", "miniatura"])

        // Search and selection filter cleanly without mutating stored data.
        library2.query = "youtube"
        XCTAssertEqual(library2.visibleItems.count, 1)
        library2.select(name: "youtube-studio")
        XCTAssertEqual(library2.selectedEntry?.name, "youtube-studio")
        library2.query = "nie-istnieje"
        XCTAssertTrue(library2.visibleItems.isEmpty)
        library2.query = ""
        XCTAssertEqual(library2.visibleItems.count, 1)

        // Only SKILL.md lives inside the skill folder; revision JSON lives outside.
        let skillFolder = libraryRoot.appendingPathComponent("items/youtube-studio")
        let filesInFolder = try FileManager.default.contentsOfDirectory(atPath: skillFolder.path)
        XCTAssertEqual(filesInFolder, ["SKILL.md"])
        let revFile = libraryRoot.appendingPathComponent("revisions/youtube-studio.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: revFile.path))
        XCTAssertEqual(yieldCount, 0)
    }

    // MARK: - Review-exact-bytes enforcement, save lock & draft identity across await

    func testApproveDraftRefusesWithoutExactReviewAndBlocksCancelBackDuringSave() async throws {
        let gate = SaveGate()
        let store = makeStore(beforeCommitHook: { _ in
            await gate.arriveAndWait()
        })
        let library = SkillLibrary(store: store, studioMode: studio, offscreen: true)
        library.beginNewDraft()
        library.draft?.name = "alpha-skill"
        library.draft?.description = "Valid description."
        library.draft?.instructions = "Step one."

        // 1. Refuse approving straight from edit step without reviewing.
        let approvedWithoutReview = await library.approveDraft()
        XCTAssertFalse(approvedWithoutReview)
        XCTAssertNotNil(library.draft?.errorMessage)

        // 2. Advance to review, then mutate description -> exact bytes changed -> refuse.
        XCTAssertTrue(library.advanceDraftToReview())
        library.draft?.description = "Changed after review."
        let approvedAfterTextEdit = await library.approveDraft()
        XCTAssertFalse(approvedAfterTextEdit)
        XCTAssertNotNil(library.draft?.errorMessage)

        // 3. Advance to review, then mutate local assignments -> refuse.
        XCTAssertTrue(library.advanceDraftToReview())
        library.draft?.requiredDataText = "title"
        let approvedAfterAssignmentEdit = await library.approveDraft()
        XCTAssertFalse(approvedAfterAssignmentEdit)
        XCTAssertNotNil(library.draft?.errorMessage)

        // 4. Advance to review and start save; cancel/back/newDraft must be blocked while saving.
        XCTAssertTrue(library.advanceDraftToReview())
        let savingTask = Task {
            let result = await library.approveDraft()
            await gate.abortIfNotEntered()
            return result
        }
        let entered = await gate.waitUntilEntered()
        XCTAssertTrue(entered, "Expected save to reach beforeCommitHook; draft error: \(String(describing: library.draft?.errorMessage))")
        if entered {
            XCTAssertTrue(library.isSaving)
            let savedDraftID = library.draft?.id
            library.cancelDraft()
            XCTAssertEqual(library.draft?.id, savedDraftID)
            library.returnDraftToEdit()
            XCTAssertEqual(library.draft?.step, .review)
            library.beginNewDraft()
            XCTAssertEqual(library.draft?.id, savedDraftID)
        }

        await gate.release()
        let succeeded = await savingTask.value
        XCTAssertTrue(succeeded)
        XCTAssertFalse(library.isSaving)
        XCTAssertNil(library.draft)
    }

    func testDraftIdentityCheckDoesNotOverwriteDifferentDraftAfterAwaitFailure() async throws {
        let gate = SaveGate()
        fakeKeychain.addFailure = errSecAuthFailed
        let store = makeStore(beforeCommitHook: { _ in
            await gate.arriveAndWait()
        })
        let library = SkillLibrary(store: store, studioMode: studio, offscreen: true)
        library.beginNewDraft()
        library.draft?.name = "first-skill"
        library.draft?.description = "First."
        library.draft?.instructions = "Do one."
        XCTAssertTrue(library.advanceDraftToReview())

        let saveTask = Task {
            let result = await library.approveDraft()
            await gate.abortIfNotEntered()
            return result
        }
        let entered = await gate.waitUntilEntered()
        XCTAssertTrue(entered, "Expected save to reach beforeCommitHook; draft error: \(String(describing: library.draft?.errorMessage))")

        // Simulate a replaced draft directly to verify identity guard on completion.
        let replacement = SkillDraftState(name: "second-skill", description: "Second.", instructions: "Do two.")
        library.draft = replacement

        await gate.release()
        let result = await saveTask.value
        XCTAssertFalse(result)
        XCTAssertEqual(library.draft?.id, replacement.id)
        XCTAssertNil(library.draft?.errorMessage)
    }

    // MARK: - B1–B3: Conflicts, stale entries, races, and error safety

    func testNameConflictsRefuseExistingStaleRevisionKeychainAndReadFailure() async throws {
        let store = makeStore()
        let first = try await store.approve(markdown: youtubeSkillMD)
        let originalDigest = fakeKeychain.rawValue(for: SkillLibraryStore.keychainAccount(for: "youtube-studio"))

        // 1. Exact conflict refuses without touching existing data or Keychain.
        let colliding = "---\nname: \"youtube-studio\"\ndescription: \"Próba nadpisania.\"\n---\nZła treść."
        do {
            try await store.approve(markdown: colliding)
            XCTFail("Expected nameConflict")
        } catch SkillLibraryError.nameConflict(let existing) {
            XCTAssertEqual(existing, "youtube-studio")
        }
        let verified = try await store.readVerified(name: "youtube-studio")
        XCTAssertEqual(verified, first)
        XCTAssertEqual(fakeKeychain.rawValue(for: SkillLibraryStore.keychainAccount(for: "youtube-studio")), originalDigest)

        // 2. Stale revision file without folder refuses conflict without touching it.
        let staleRevURL = libraryRoot.appendingPathComponent("revisions/stale-rev.json")
        let staleBytes = Data("{\"stale\":true}".utf8)
        try staleBytes.write(to: staleRevURL)
        do {
            try await store.approve(markdown: "---\nname: \"stale-rev\"\ndescription: \"New.\"\n---\nBody.")
            XCTFail("Expected nameConflict for stale revision")
        } catch SkillLibraryError.nameConflict {}
        XCTAssertEqual(try Data(contentsOf: staleRevURL), staleBytes)

        // 3. Stale Keychain entry without folder or revision refuses conflict without touching it.
        let staleAccount = SkillLibraryStore.keychainAccount(for: "stale-kc")
        fakeKeychain.seed("existing-anchor", account: staleAccount)
        do {
            try await store.approve(markdown: "---\nname: \"stale-kc\"\ndescription: \"New.\"\n---\nBody.")
            XCTFail("Expected nameConflict for stale Keychain")
        } catch SkillLibraryError.nameConflict {}
        XCTAssertEqual(fakeKeychain.rawValue(for: staleAccount), "existing-anchor")

        // 4. Keychain read failure refuses save.
        fakeKeychain.readFailure = errSecAuthFailed
        do {
            try await store.approve(markdown: "---\nname: \"kc-fail\"\ndescription: \"New.\"\n---\nBody.")
            XCTFail("Expected keychainFailed")
        } catch SkillLibraryError.integrityFailed(.keychainFailed(errSecAuthFailed)) {}
        fakeKeychain.readFailure = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: libraryRoot.appendingPathComponent("items/kc-fail").path))

        // 5. Directory listing failure (items replaced by regular file) refuses save.
        let badRoot = tempRoot.appendingPathComponent("BadItemsRoot", isDirectory: true)
        try FileManager.default.createDirectory(at: badRoot, withIntermediateDirectories: true)
        try Data("not-a-dir".utf8).write(to: badRoot.appendingPathComponent("items"))
        let badStore = makeStore(root: badRoot)
        do {
            try await badStore.approve(markdown: youtubeSkillMD)
            XCTFail("Expected unsafeEntry on non-directory items")
        } catch SkillLibraryError.integrityFailed(.unsafeEntry("items")) {}
    }

    func testConcurrentApproveRaceAllowsExactlyOneWinnerAndKeepsExistingKeychain() async throws {
        let store = makeStore()
        let mdA = "---\nname: \"race-skill\"\ndescription: \"Writer A.\"\n---\nBody A."
        let mdB = "---\nname: \"race-skill\"\ndescription: \"Writer B.\"\n---\nBody B."

        async let first: Result<VerifiedSkillSnapshot, Error> = {
            do { return .success(try await store.approve(markdown: mdA)) }
            catch { return .failure(error) }
        }()
        async let second: Result<VerifiedSkillSnapshot, Error> = {
            do { return .success(try await store.approve(markdown: mdB)) }
            catch { return .failure(error) }
        }()

        let results = await [first, second]
        let successes = results.compactMap { try? $0.get() }
        let conflicts = results.filter {
            if case .failure(SkillLibraryError.nameConflict) = $0 { return true }
            return false
        }
        XCTAssertEqual(successes.count, 1)
        XCTAssertEqual(conflicts.count, 1)
        let verified = try await store.readVerified(name: "race-skill")
        XCTAssertEqual(verified, try XCTUnwrap(successes.first))
    }

    func testWriteAndKeychainFailuresLeaveNoPartialEntries() async throws {
        // 1. Keychain add failure leaves empty library.
        fakeKeychain.addFailure = errSecAuthFailed
        let store1 = makeStore()
        do {
            try await store1.approve(markdown: youtubeSkillMD)
            XCTFail("Expected keychainWriteFailed")
        } catch SkillLibraryError.keychainWriteFailed {}
        let afterKcFail = try await store1.list()
        XCTAssertTrue(afterKcFail.isEmpty)
        let revsAfterKcFail = try FileManager.default.contentsOfDirectory(atPath: libraryRoot.appendingPathComponent("revisions").path)
        XCTAssertTrue(revsAfterKcFail.isEmpty)
        fakeKeychain.addFailure = nil

        // 2. Disk revision write failure leaves empty library.
        struct DiskFailure: Error {}
        for failInstruction in [true, false] {
            let store2 = makeStore(beforeSync: { name in
                if (name == "SKILL.md") == failInstruction { throw DiskFailure() }
            })
            do {
                try await store2.approve(markdown: youtubeSkillMD)
                XCTFail("Expected writeFailed")
            } catch SkillLibraryError.writeFailed {}
            let afterRevFail = try await store1.list()
            XCTAssertTrue(afterRevFail.isEmpty)
            let staging = libraryRoot.appendingPathComponent("staging")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
        }

        // 3. Race duplicate in Keychain during commit does NOT delete existing Keychain entry.
        let raceAccount = SkillLibraryStore.keychainAccount(for: "dup-kc")
        let kc = fakeKeychain!
        let raceStore = makeStore(beforeCommitHook: { _ in
            kc.seed("winner-digest", account: raceAccount)
        })
        do {
            try await raceStore.approve(markdown: "---\nname: \"dup-kc\"\ndescription: \"Race.\"\n---\nBody.")
            XCTFail("Expected nameConflict on duplicate Keychain item")
        } catch SkillLibraryError.nameConflict {}
        XCTAssertEqual(fakeKeychain.rawValue(for: raceAccount), "winner-digest")
        let afterDup = try await store1.list()
        XCTAssertTrue(afterDup.isEmpty)
    }

    func testUnavailableKeychainAfterAddKeepsRecoverableFilesAndRejectsTampering() async throws {
        let store = makeStore()
        fakeKeychain.failAfterAdding = true
        do {
            try await store.approve(markdown: youtubeSkillMD)
            XCTFail("Expected verificationPending")
        } catch SkillLibraryError.verificationPending {}
        let pending = try await store.list()
        XCTAssertEqual(pending.first?.status, .draft(.keychainFailed(errSecAuthFailed)))
        XCTAssertNil(pending.first?.snapshot)
        fakeKeychain.readFailure = nil
        let recovered = try await makeStore().readVerified(name: "youtube-studio")
        XCTAssertEqual(recovered.document.rawMarkdown, youtubeSkillMD)
        let file = libraryRoot.appendingPathComponent("items/youtube-studio/SKILL.md")
        try Data((youtubeSkillMD + "\nChanged").utf8).write(to: file)
        let changed = try await store.list()
        XCTAssertEqual(changed.first?.status, .draft(.digestMismatch))
        XCTAssertNil(changed.first?.snapshot)
        let exported = try await store.verifiedSkills()
        XCTAssertTrue(exported.isEmpty)
    }

    func testConfirmationSavedDespiteAReportedFailureNeverBlocksTheName() async throws {
        fakeKeychain.addFailure = errSecInternalError
        fakeKeychain.addsDespiteFailure = true
        let saved = try await makeStore().approve(markdown: youtubeSkillMD)
        XCTAssertEqual(saved.revision.revision, 1)

        // The same, but nobody can tell at first. The files wait for the answer.
        fakeKeychain.failAfterAdding = true
        do {
            try await makeStore().approve(markdown: "---\nname: \"later\"\ndescription: \"Later.\"\n---\nBody.")
            XCTFail("Expected verificationPending")
        } catch SkillLibraryError.verificationPending {}
        fakeKeychain.readFailure = nil
        let recovered = try await makeStore().readVerified(name: "later")
        XCTAssertEqual(recovered.revision.revision, 1)
    }

    func testApproveWaitsForAnotherCopyChangingTheLibrary() async throws {
        let store = makeStore()
        _ = try await store.list()
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        let fd = Darwin.open(libraryRoot.path, O_RDONLY | O_DIRECTORY)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        do {
            try await store.approve(markdown: youtubeSkillMD)
            XCTFail("Expected busy")
        } catch SkillLibraryError.busy {}
        Darwin.close(fd)
        for folder in ["items", "revisions", "staging"] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: libraryRoot.appendingPathComponent(folder).path), [], folder)
        }
        XCTAssertNil(fakeKeychain.rawValue(for: SkillLibraryStore.keychainAccount(for: "youtube-studio")))
        let saved = try await store.approve(markdown: youtubeSkillMD)
        XCTAssertEqual(saved.revision.revision, 1)
    }

    func testKeychainAdapterNeverUpdatesExistingConfirmation() {
        var saved: Data?
        let calls = SecItemCalls(copyMatching: { _, output in
            guard let saved else { return errSecItemNotFound }
            output?.pointee = saved as CFData
            return errSecSuccess
        }, add: { attributes in
            let values = attributes as NSDictionary
            XCTAssertEqual(values[kSecAttrSynchronizable] as? Bool, false)
            guard saved == nil else { return errSecDuplicateItem }
            saved = values[kSecValueData] as? Data
            return errSecSuccess
        }, update: { _, _ in XCTFail("Unexpected update"); return errSecParam },
           delete: { _ in XCTFail("Unexpected deletion"); return errSecParam })
        let adapter = KeychainSkillIntegrityStore(calls: calls)
        XCTAssertEqual(adapter.readDigest(account: "test"), .notFound)
        XCTAssertEqual(adapter.addNewDigest("original", account: "test"), .added)
        XCTAssertEqual(adapter.addNewDigest("other", account: "test"), .duplicate)
        XCTAssertEqual(adapter.readDigest(account: "test"), .found("original"))
    }

    func testCancelKeepsNonemptyDraftUntilDiscardAndAnnouncesValidationErrors() {
        var announcements: [String] = []
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { announcements.append($0) })
        library.beginNewDraft()
        library.draft?.name = "new-skill"
        XCTAssertFalse(library.advanceDraftToReview())
        XCTAssertEqual(announcements.last, library.draft?.errorMessage)
        library.cancelDraft()
        XCTAssertTrue(library.confirmsDiscard)
        XCTAssertEqual(library.draft?.name, "new-skill")
        library.discardDraft()
        XCTAssertNil(library.draft)
    }

    // MARK: - Isolation, parent/leaf symlinks, hard links, extra untouched files & reload failure

    func testExternalLibrariesAreNeverScannedOrListed() async throws {
        let decoyFolder = externalAgentsRoot.appendingPathComponent("youtube-studio", isDirectory: true)
        try FileManager.default.createDirectory(at: decoyFolder, withIntermediateDirectories: true)
        try Data("---\nname: \"youtube-studio\"\ndescription: \"Obcy skill.\"\n---\nNie wolno czytać.\n".utf8)
            .write(to: decoyFolder.appendingPathComponent("SKILL.md"))

        let store = makeStore()
        let emptyList = try await store.list()
        XCTAssertTrue(emptyList.isEmpty)

        try await store.approve(markdown: youtubeSkillMD)
        let after = try await store.list()
        XCTAssertEqual(after.map(\.name), ["youtube-studio"])
        XCTAssertTrue(after.first?.description.contains("Przygotowuje") == true)
        XCTAssertFalse(after.first?.description.contains("Obcy") == true)
    }

    func testSymlinksInParentsRootLeavesAndHardLinksAreRejected() async throws {
        // 1. Symlink in parent directory of root is rejected by list, readVerified, and approve.
        let realParent = tempRoot.appendingPathComponent("RealParent", isDirectory: true)
        try FileManager.default.createDirectory(at: realParent, withIntermediateDirectories: true)
        let linkedParent = tempRoot.appendingPathComponent("LinkedParent", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedParent, withDestinationURL: realParent)
        let rootUnderSymlink = linkedParent.appendingPathComponent("Skills", isDirectory: true)
        let symlinkParentStore = makeStore(root: rootUnderSymlink)

        do {
            _ = try await symlinkParentStore.list()
            XCTFail("Expected unsafeEntry for symlinked parent")
        } catch SkillLibraryError.integrityFailed(.unsafeEntry) {}
        do {
            _ = try await symlinkParentStore.readVerified(name: "youtube-studio")
            XCTFail("Expected unsafeEntry for symlinked parent")
        } catch SkillLibraryError.integrityFailed(.unsafeEntry) {}
        do {
            try await symlinkParentStore.approve(markdown: youtubeSkillMD)
            XCTFail("Expected unsafeEntry for symlinked parent")
        } catch SkillLibraryError.integrityFailed(.unsafeEntry) {}

        // 2. Hard-linked SKILL.md and symlinked SKILL.md are rejected in both list and readVerified.
        let store = makeStore()
        _ = try await store.approve(markdown: youtubeSkillMD)
        let skillFolder = libraryRoot.appendingPathComponent("items/youtube-studio")
        let skillFile = skillFolder.appendingPathComponent("SKILL.md")
        let hardlinkAlias = externalAgentsRoot.appendingPathComponent("hardlink-alias.md")
        XCTAssertEqual(Darwin.link(skillFile.path, hardlinkAlias.path), 0)

        let listedHardlink = try await store.list()
        guard case .draft(.unsafeEntry(let reason)) = listedHardlink.first?.status else {
            return XCTFail("Expected unsafeEntry for hardlink, got \(String(describing: listedHardlink.first?.status))")
        }
        XCTAssertTrue(reason.contains("hardlink"))
        do {
            _ = try await store.readVerified(name: "youtube-studio")
            XCTFail("Expected readVerified to reject hardlink")
        } catch SkillLibraryError.integrityFailed(.unsafeEntry) {}
        try FileManager.default.removeItem(at: hardlinkAlias)

        // 3. Hard-linked revision JSON is rejected.
        let revFile = libraryRoot.appendingPathComponent("revisions/youtube-studio.json")
        let revAlias = externalAgentsRoot.appendingPathComponent("rev-alias.json")
        XCTAssertEqual(Darwin.link(revFile.path, revAlias.path), 0)
        let listedRevHardlink = try await store.list()
        guard case .draft(.unsafeEntry(let revReason)) = listedRevHardlink.first?.status else {
            return XCTFail("Expected unsafeEntry for hardlinked revision, got \(String(describing: listedRevHardlink.first?.status))")
        }
        XCTAssertTrue(revReason.contains("hardlink"))
        try FileManager.default.removeItem(at: revAlias)

        // 4. Symlink inside skill folder is rejected without reading or deleting it.
        let outsideTarget = externalAgentsRoot.appendingPathComponent("outside.txt")
        try Data("secret".utf8).write(to: outsideTarget)
        let symlink = skillFolder.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outsideTarget)
        let listedSymlink = try await store.list()
        guard case .draft(.unsafeEntry) = listedSymlink.first?.status else {
            return XCTFail("Expected unsafeEntry for symlink, got \(String(describing: listedSymlink.first?.status))")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: symlink.path))
    }

    func testExtraFileIsNotReadOrDeletedAndTamperingAuthorOrDateMarksDraft() async throws {
        let store = makeStore()
        _ = try await store.approve(markdown: youtubeSkillMD)
        let skillFolder = libraryRoot.appendingPathComponent("items/youtube-studio")

        // Extra regular file with mode 0o000: listing must NOT try to read or delete it.
        let extra = skillFolder.appendingPathComponent(".hidden-extra.txt")
        try Data("untouched".utf8).write(to: extra)
        chmod(extra.path, 0o000)
        defer { chmod(extra.path, 0o600) }

        let listedExtra = try await store.list()
        XCTAssertEqual(listedExtra.first?.status, .draft(.digestMismatch))
        let verifiedOnExtra = try await store.verifiedSkills()
        XCTAssertTrue(verifiedOnExtra.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extra.path))
        chmod(extra.path, 0o600)
        XCTAssertEqual(try String(contentsOf: extra, encoding: .utf8), "untouched")
        try FileManager.default.removeItem(at: extra)

        // Tampering with author or approvedAt in revision JSON must fail integrity checks.
        let revFile = libraryRoot.appendingPathComponent("revisions/youtube-studio.json")
        let originalRevData = try Data(contentsOf: revFile)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: originalRevData) as? [String: Any])
        json["author"] = "spoofed-author"
        try JSONSerialization.data(withJSONObject: json).write(to: revFile)
        let listedTamperedAuthor = try await store.list()
        XCTAssertEqual(listedTamperedAuthor.first?.status, .draft(.corruptRevision))

        json["author"] = "local"
        json["approvedAt"] = "2020-01-01T00:00:00Z"
        try JSONSerialization.data(withJSONObject: json).write(to: revFile)
        let listedTamperedDate = try await store.list()
        XCTAssertEqual(listedTamperedDate.first?.status, .draft(.corruptRevision))
    }

    func testReloadFailureClearsStaleItems() async throws {
        let store = makeStore()
        _ = try await store.approve(markdown: youtubeSkillMD)
        let library = SkillLibrary(store: store, studioMode: studio, offscreen: true)
        await library.reload()
        XCTAssertEqual(library.items.count, 1)
        XCTAssertEqual(library.selectedName, "youtube-studio")

        // Replace items directory with a regular file so reload() throws.
        let itemsURL = libraryRoot.appendingPathComponent("items")
        let backupURL = tempRoot.appendingPathComponent("items-backup")
        try FileManager.default.moveItem(at: itemsURL, to: backupURL)
        try Data("broken".utf8).write(to: itemsURL)

        await library.reload()
        if case .failed = library.loadState {
            XCTAssertTrue(library.items.isEmpty)
            XCTAssertNil(library.selectedName)
        } else {
            XCTFail("Expected .failed loadState, got \(library.loadState)")
        }
    }

    // MARK: - Capture privacy, offscreen close, real Settings wiring & keyboard

    func testLibraryWindowMenusAlwaysHiddenAndOffscreenCloseDoesNotYieldApp() async throws {
        studio.showOrbInCapture = true
        studio.showBubbleInCapture = true
        studio.showNoteShelfInCapture = true
        studio.showCommandBarInCapture = true
        studio.showConfirmationInCapture = true

        var yieldCalls = 0
        let library = SkillLibrary(
            store: makeStore(),
            studioMode: studio,
            offscreen: true,
            yieldToPreviousApp: { yieldCalls += 1 }
        )
        library.show()
        XCTAssertTrue(library.isWindowOpenForTesting)
        XCTAssertEqual(library.windowSharingTypeForTesting, NSWindow.SharingType.none)

        studio.showConfirmationInCapture = false
        XCTAssertEqual(library.windowSharingTypeForTesting, NSWindow.SharingType.none)

        library.closeWindowForTesting()
        XCTAssertEqual(yieldCalls, 0, "Closing an offscreen test window must never yield/activate another app")
    }

    func testRealSettingsWindowControllerAndOrbMenuOpenSameSharedLibrary() async throws {
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true)
        defer { library.closeWindowForTesting() }

        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.cliInstallCheck = { _ in false }
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        let bar = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studio)
        let orb = OrbController(
            bar: bar,
            settings: settings,
            defaults: defaults,
            offscreen: true,
            studioMode: studio,
            toggleBar: {},
            openAppearance: {},
            openSkills: { library.show() }
        )

        let orbMenu = orb.makeMenu()
        XCTAssertEqual(CaptureMenuVisibility.shared.forcedSharingType(for: orbMenu), NSWindow.SharingType.none)
        let skillsIndex = try XCTUnwrap(orbMenu.items.firstIndex { $0.title == L10n.tr("orb.menu.skills") })
        orbMenu.performActionForItem(at: skillsIndex)
        XCTAssertTrue(library.isWindowOpenForTesting)
        let openedFromOrb = try XCTUnwrap(library.windowForTesting)

        // Wire the REAL SettingsWindowController and press its actual "Otwórz Skille" button.
        let settingsController = SettingsWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus() },
            permissions: TestSkillPermissions(),
            shortcuts: ShortcutCenter(settings: settings, registrar: InertHotKeyRegistrar()),
            keys: keys,
            codexStatusProvider: { nil },
            onOpenSkills: { library.show() },
            autosavesFrame: false
        )
        settingsController.selectSection(.commands)
        let settingsWindow = settingsController.windowForTesting
        settingsWindow.alphaValue = 0
        settingsWindow.ignoresMouseEvents = true
        settingsWindow.contentView?.layoutSubtreeIfNeeded()
        AccessibleTexts.enable(true)
        defer {
            settingsWindow.delegate = nil
            settingsWindow.close()
            AccessibleTexts.enable(false)
        }

        let openTitle = L10n.tr("settings.commands.skills.open")
        var foundButton: NSObject?
        for _ in 0..<15 {
            _ = AccessibleTexts.all(in: settingsWindow)
            settingsWindow.contentView?.layoutSubtreeIfNeeded()
            if let match = findAccessibilityButton(titled: openTitle, in: settingsWindow) {
                foundButton = match
                break
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        let button = try XCTUnwrap(
            foundButton,
            "Settings → Commands must expose real button '\(openTitle)'"
        )
        _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
        XCTAssertTrue(library.windowForTesting === openedFromOrb)
    }

    func testKeyboardArrowSelectionSortsAndClamps() async throws {
        let store = makeStore()
        _ = try await store.approve(markdown: youtubeSkillMD)
        _ = try await store.approve(markdown: "---\nname: \"alpha-notes\"\ndescription: \"Second skill.\"\n---\nRead notes.")

        let library = SkillLibrary(store: store, studioMode: studio, offscreen: true)
        await library.reload()
        XCTAssertEqual(library.items.map(\.name), ["alpha-notes", "youtube-studio"])
        XCTAssertEqual(library.selectedEntry?.name, "alpha-notes")
        XCTAssertEqual(library.moveSelection(by: 1), "youtube-studio")
        XCTAssertEqual(library.moveSelection(by: 1), "youtube-studio")
        XCTAssertEqual(library.moveSelection(by: -1), "alpha-notes")
    }

    // MARK: - PL/EN, light & dark system appearance, small window, draft & review, privacy

    func testRendersLibraryDraftAndReviewInPolishEnglishLightDarkAndCompactWindow() async throws {
        let store = makeStore()
        _ = try await store.approve(markdown: youtubeSkillMD)
        let library = SkillLibrary(store: store, studioMode: studio, offscreen: true)
        await library.reload()

        let previousStyle = AppearanceStore.shared.style
        let previousAppAppearance = NSApp.appearance
        defer {
            AppearanceStore.shared.set(previousStyle)
            NSApp.appearance = previousAppAppearance
        }

        let systemAppearances: [NSAppearance.Name] = [.aqua, .darkAqua]
        let languages: [ResolvedInterfaceLanguage] = [.polish, .english]
        let sizes: [CGSize] = [CGSize(width: 800, height: 526), CGSize(width: 640, height: 420)]

        // Render main library window under both system appearances (window itself stays darkAqua + sharingType .none).
        for sysName in systemAppearances {
            NSApp.appearance = NSAppearance(named: sysName)
            library.show()
            let win = try XCTUnwrap(library.windowForTesting)
            XCTAssertEqual(win.appearance?.name, .darkAqua)
            XCTAssertEqual(win.sharingType, .none)
            for lang in languages {
                AppLocalization.shared.setSelection(lang == .polish ? .polish : .english)
                for size in sizes {
                    render(view: SkillLibraryView(library: library), size: size)
                }
            }
            library.closeWindowForTesting()
        }

        // Render draft edit sheet and draft review sheet (with invisible chars, HTML & YAML comments).
        library.beginNewDraft()
        library.draft?.mode = .raw
        library.draft?.rawMarkdown = """
        ---
        # stealth yaml
        name: "review-sample"
        description: "Hidden\u{200B}desc"
        ---
        Body text\u{2800}here.
        <!-- hidden comment -->
        """
        library.draft?.requiredDataText = "title, tags"
        library.draft?.appsText = "Safari"
        for lang in languages {
            AppLocalization.shared.setSelection(lang == .polish ? .polish : .english)
            for size in sizes {
                render(view: SkillDraftSheet(library: library), size: size)
            }
        }
        XCTAssertTrue(library.advanceDraftToReview())
        for lang in languages {
            AppLocalization.shared.setSelection(lang == .polish ? .polish : .english)
            for size in sizes {
                render(view: SkillDraftSheet(library: library), size: size)
            }
        }
    }

    private func render<V: View>(view: V, size: CGSize) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return XCTFail("Failed bitmap rep for size \(size)")
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        XCTAssertGreaterThan(rep.pixelsWide, 0)
        XCTAssertGreaterThan(rep.pixelsHigh, 0)
    }

    private func findAccessibilityButton(titled title: String, in window: NSWindow) -> NSObject? {
        guard let content = window.contentView else { return nil }
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return nil }
            func read(_ name: String) -> Any? {
                object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil
            }
            let role = read("accessibilityRole") as? String
            let labels = ["accessibilityLabel", "accessibilityTitle"].compactMap { key -> String? in
                let value = read(key)
                return value as? String ?? (value as? NSAttributedString)?.string
            }
            if role == "AXButton", labels.contains(title) {
                return object
            }
            if let children = read("accessibilityChildren") as? [Any] {
                for case let child as NSObject in children {
                    if let match = visit(child) { return match }
                }
            }
            if let view = object as? NSView {
                for subview in view.subviews {
                    if let match = visit(subview) { return match }
                }
            }
            return nil
        }
        return visit(content)
    }
}
