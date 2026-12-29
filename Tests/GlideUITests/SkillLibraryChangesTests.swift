import AppKit
import Darwin
import GlideCore
import GlideTestSupport
import Security
import SwiftUI
import XCTest
@testable import Glide

/// Editing, exporting and removing skills, on synthetic files in a temporary folder and with a fake Keychain.
@MainActor
final class SkillLibraryChangesTests: XCTestCase {
    private var temp: URL!
    private var root: URL!
    private var keychain: FakeSkillIntegrityKeychain!
    private var studio: GlideStudioMode!

    private let first = "---\nname: \"alpha\"\ndescription: \"First.\"\n---\n\nStep one.\n"
    private let second = "---\nname: \"alpha\"\ndescription: \"First.\"\n---\n\nStep two.\n"
    private let guide = Data("Guide\n".utf8)
    private let image = Data([0x89, 0x50, 0, 0xFF, 1])
    private struct DiskFailure: Error {}

    override func setUp() async throws {
        try await super.setUp()
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("hg-skill-changes-\(UUID().uuidString)")
        root = temp.appendingPathComponent("Support/Skills", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        keychain = FakeSkillIntegrityKeychain()
        studio = GlideStudioMode(defaults: InMemoryDefaults())
        AppLocalization.shared.setSelection(.polish)
    }

    override func tearDown() async throws {
        for name in ["items", "revisions", "staging", "pending"] { chmod(root.appendingPathComponent(name).path, 0o700) }
        try? FileManager.default.removeItem(at: temp)
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeStore(beforeSync: (@Sendable (String) throws -> Void)? = nil,
                           hook: (@Sendable (String) async -> Void)? = nil,
                           step: (@Sendable (SkillChangeStep) -> Void)? = nil) -> SkillLibraryStore {
        SkillLibraryStore(root: root, keychain: keychain, now: { Date(timeIntervalSince1970: 1_700_000_000) },
                          beforeSync: beforeSync, beforeCommitHook: hook, changeStep: step)
    }

    private func account(_ name: String) -> String { SkillLibraryStore.keychainAccount(for: name) }
    private func item(_ path: String) -> URL { root.appendingPathComponent("items/\(path)") }

    /// Every file below `url` with its bytes.
    private func contents(_ url: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) {
            var isFolder: ObjCBool = false
            let file = url.appendingPathComponent(path)
            FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder)
            if !isFolder.boolValue { result[path] = try Data(contentsOf: file) }
        }
        return result
    }

    /// `alpha` in revision 2 with two attachments, approved the way a user would, and an untouched neighbor `beta`.
    @discardableResult
    private func seed() async throws -> VerifiedSkillSnapshot {
        let store = makeStore()
        try await store.approve(markdown: first, assignments: SkillLocalAssignments(requiredData: ["title"], apps: ["Safari"]))
        try await store.approve(markdown: "---\nname: \"beta\"\ndescription: \"Neighbor.\"\n---\nStay.")
        for folder in ["references/deep", "assets"] {
            try FileManager.default.createDirectory(at: item("alpha/\(folder)"), withIntermediateDirectories: true)
        }
        try guide.write(to: item("alpha/references/deep/guide.md"))
        try image.write(to: item("alpha/assets/image.png"))
        let listed = try await store.list()
        XCTAssertEqual(listed.first?.status, .draft(.digestMismatch))
        let base = try await store.editBase(name: "alpha")
        XCTAssertFalse(base.isVerified)
        XCTAssertEqual(base.approved?.revision, 1)
        let saved = try await store.update(base: base, markdown: first, assignments: base.revision?.assignments ?? .empty)
        XCTAssertEqual(saved.revision.revision, 2)
        try assertNoWorkingFiles()
        return saved
    }

    private func assertNoWorkingFiles(line: UInt = #line) throws {
        for name in ["staging", "pending"] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(name).path), [], name, line: line)
        }
    }

    private func assertThrows(_ expected: SkillLibraryError, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? SkillLibraryError, expected, line: line)
        }
    }

    // MARK: - Editing

    func testEditShowsDifferencesAndSavesExactlyTheReviewedRevisionWithAttachments() async throws {
        try await seed()
        var announced: [String] = []
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { announced.append($0) })
        await library.reload()
        library.select(name: "alpha")
        await library.beginEditing()
        XCTAssertEqual(library.draft?.mode, .form)
        XCTAssertEqual(library.draft?.instructions, "Step one.")
        library.draft?.instructions = "Step two."
        library.draft?.appsText = "Finder"
        XCTAssertTrue(library.advanceDraftToReview())
        let comparison = try XCTUnwrap(library.draft?.comparison)
        XCTAssertEqual(comparison.source, .approved(2))
        XCTAssertEqual(comparison.newRevision, 3)
        XCTAssertEqual(comparison.instructionRows.filter { $0.kind == .removed }.map(\.text), ["Step one."])
        XCTAssertEqual(comparison.instructionRows.filter { $0.kind == .added }.map(\.text), ["Step two."])
        XCTAssertEqual(comparison.files.map(\.path), ["SKILL.md", "assets/image.png", "references/deep/guide.md"])
        XCTAssertEqual(comparison.files.map(\.kind), [.changed, .unchanged, .unchanged])
        XCTAssertEqual(comparison.previews["assets/image.png"], .binary)
        XCTAssertEqual(comparison.previews["references/deep/guide.md"], .text("Guide\n", hasHidden: false))
        XCTAssertEqual(comparison.oldAssignments?.apps, ["Safari"])

        // An edit after the review takes the approval away.
        library.draft?.instructions = "Step three."
        XCTAssertNil(library.draft?.comparison)
        let refused = await library.approveDraft()
        XCTAssertFalse(refused)
        library.draft?.instructions = "Step two."
        XCTAssertTrue(library.advanceDraftToReview())
        let saved = await library.approveDraft()
        XCTAssertTrue(saved)
        XCTAssertNil(library.draft)
        XCTAssertEqual(library.selectedEntry?.revision, 3)
        XCTAssertTrue(announced.last?.contains("rewizja 3") == true)

        let restarted = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(restarted.document.rawMarkdown, second)
        XCTAssertEqual(restarted.revision.assignments, SkillLocalAssignments(requiredData: ["title"], apps: ["Finder"]))
        XCTAssertEqual(try contents(item("alpha")),
                       ["SKILL.md": Data(second.utf8), "references/deep/guide.md": guide, "assets/image.png": image])
        try assertNoWorkingFiles()
    }

    func testChangingOnlyAssignmentsMakesANewRevisionAndNoChangeIsRefused() async throws {
        let before = try await seed()
        let store = makeStore()
        let base = try await store.editBase(name: "alpha")
        await assertThrows(.unchanged) { try await store.update(base: base, markdown: self.first, assignments: before.revision.assignments) }
        let after = try await store.update(base: base, markdown: first, assignments: SkillLocalAssignments(requiredData: ["title", "tags"]))
        XCTAssertEqual(after.revision.revision, 3)
        XCTAssertEqual(after.revision.folderDigest, before.revision.folderDigest)
        XCTAssertNotEqual(after.revision.combinedDigest, before.revision.combinedDigest)
        XCTAssertEqual(after.filesByPath, before.filesByPath)
        XCTAssertEqual(keychain.rawValue(for: account("alpha")), after.revision.combinedDigest)
        try assertNoWorkingFiles()
        // The older review can no longer be approved.
        await assertThrows(.changedUnderneath("alpha")) { try await store.update(base: base, markdown: self.second, assignments: .empty) }

        let library = SkillLibrary(store: store, studioMode: studio, offscreen: true, announce: { _ in })
        await library.reload()
        await library.beginEditing()
        XCTAssertFalse(library.advanceDraftToReview())
        XCTAssertEqual(library.draft?.errorMessage, L10n.tr("skills.error.unchanged"))
        library.cancelDraft()
        XCTAssertNil(library.draft, "Closing an untouched edit needs no question")
    }

    func testChangingOnlyTheUnicodeSpellingOfAnAssignmentInvalidatesReview() async throws {
        try await seed()
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in })
        await library.reload()
        await library.beginEditing()
        library.draft?.appsText = "Café"
        XCTAssertTrue(library.advanceDraftToReview())
        library.draft?.appsText = "Cafe\u{301}"
        XCTAssertNil(library.draft?.reviewedAssignments)
        let refused = await library.approveDraft()
        XCTAssertFalse(refused)
        let kept = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(kept.revision.revision, 2)
    }

    func testCancelChangesNothing() async throws {
        try await seed()
        let before = try contents(root)
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in })
        await library.reload()
        await library.beginEditing()
        library.draft?.instructions = "Other."
        XCTAssertTrue(library.advanceDraftToReview())
        library.cancelDraft()
        XCTAssertTrue(library.confirmsDiscard)
        library.discardDraft()
        XCTAssertEqual(try contents(root), before)
        let kept = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(kept.revision.revision, 2)
    }

    func testSourceKeepsMetadataAndTheNameCannotChange() async throws {
        let store = makeStore()
        let rich = "---\nname: \"alpha\"\ndescription: \"First.\"\nlicense: \"MIT\"\nmetadata:\n  author: \"Ada\"\n---\nBody."
        try await store.approve(markdown: rich)
        var draft = try SkillDraftState(editing: try await store.editBase(name: "alpha"))
        XCTAssertEqual(draft.mode, .raw)
        XCTAssertEqual(draft.rawMarkdown, rich)
        XCTAssertThrowsError(try draft.switchEditing(to: .form))
        XCTAssertEqual(draft.rawMarkdown, rich)
        XCTAssertTrue(draft.isPristine)
        draft.rawMarkdown = rich.replacingOccurrences(of: "alpha", with: "beta")
        XCTAssertThrowsError(try draft.buildCandidateMarkdown())
        let base = try await store.editBase(name: "alpha")
        await assertThrows(.invalidDocument(.nameFolderMismatch(declared: "beta", folder: "alpha"))) {
            try await store.update(base: base, markdown: draft.rawMarkdown, assignments: .empty)
        }
    }

    // MARK: - Failures keep the previous version

    func testDiskFailureOnAnyFileKeepsThePreviousVersionAndAttachments() async throws {
        let before = try await seed()
        let snapshot = try contents(root)
        for failing in ["SKILL.md", "guide.md", "image.png", "revision.json"] {
            let store = makeStore(beforeSync: { if $0 == failing { throw DiskFailure() } })
            let base = try await store.editBase(name: "alpha")
            do {
                try await store.update(base: base, markdown: second, assignments: .empty)
                XCTFail("Expected a failure on \(failing)")
            } catch SkillLibraryError.writeFailed {}
            XCTAssertEqual(try contents(root), snapshot, failing)
            try assertNoWorkingFiles()
            let kept = try await store.readVerified(name: "alpha")
            XCTAssertEqual(kept, before)
        }
    }

    func testKeychainFailureKeepsThePreviousVersionAndTheDraft() async throws {
        let before = try await seed()
        let snapshot = try contents(root)
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in })
        await library.reload()
        await library.beginEditing()
        library.draft?.instructions = "Step two."
        XCTAssertTrue(library.advanceDraftToReview())
        keychain.changeFailure = errSecAuthFailed
        let failed = await library.approveDraft()
        XCTAssertFalse(failed)
        XCTAssertEqual(library.draft?.instructions, "Step two.")
        XCTAssertEqual(library.draft?.errorMessage, L10n.tr("skills.error.keychain_write_failed"))
        XCTAssertEqual(try contents(root), snapshot)
        let kept = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(kept, before)
        keychain.changeFailure = nil
        let retried = await library.approveDraft()
        XCTAssertTrue(retried)
        XCTAssertEqual(library.selectedEntry?.revision, 3)
    }

    func testKeychainThatReportsFailureAfterSavingStillEndsWithOneVersion() async throws {
        try await seed()
        let store = makeStore()
        keychain.changeFailure = errSecInternalError
        keychain.changesDespiteFailure = true
        let saved = try await store.update(base: try await store.editBase(name: "alpha"), markdown: second, assignments: .empty)
        XCTAssertEqual(saved.revision.revision, 3)
        try assertNoWorkingFiles()
    }

    func testLockedKeychainKeepsBothVersionsUntilItCanTellWhichCounts() async throws {
        for wasSaved in [false, true] {
            try? FileManager.default.removeItem(at: root)
            keychain = FakeSkillIntegrityKeychain()
            try await seed()
            let store = makeStore()
            let base = try await store.editBase(name: "alpha")
            keychain.changeFailure = errSecInteractionNotAllowed
            keychain.changesDespiteFailure = wasSaved
            keychain.failsReadsAfterChange = true
            await assertThrows(.verificationPending) { try await store.update(base: base, markdown: self.second, assignments: .empty) }
            let locked = try await store.list()
            XCTAssertNil(locked.first?.snapshot)
            XCTAssertEqual(try contents(item("alpha"))["SKILL.md"], Data(first.utf8))
            XCTAssertEqual(try contents(root.appendingPathComponent("pending/alpha/folder"))["SKILL.md"], Data(second.utf8))

            keychain.readFailure = nil
            let settled = try await makeStore().readVerified(name: "alpha")
            XCTAssertEqual(settled.revision.revision, wasSaved ? 3 : 2)
            XCTAssertEqual(settled.document.rawMarkdown, wasSaved ? second : first)
            XCTAssertEqual(settled.filesByPath["assets/image.png"], image)
            try assertNoWorkingFiles()
        }
    }

    // MARK: - After the confirmation has changed

    func testBlockedFolderOrRecordBringsBackThePreviousApprovedVersion() async throws {
        for blocked in ["items", "revisions"] {
            try? FileManager.default.removeItem(at: root)
            keychain = FakeSkillIntegrityKeychain()
            let before = try await seed()
            let snapshot = try contents(root)
            let path = root.appendingPathComponent(blocked).path
            let library = SkillLibrary(store: makeStore(hook: { _ in chmod(path, 0o500) }), studioMode: studio, offscreen: true, announce: { _ in })
            await library.reload()
            await library.beginEditing()
            library.draft?.instructions = "Step two."
            XCTAssertTrue(library.advanceDraftToReview())
            let refused = await library.approveDraft()
            XCTAssertFalse(refused)
            XCTAssertEqual(library.draft?.errorMessage, L10n.tr("skills.error.write_failed"))
            XCTAssertEqual(library.draft?.instructions, "Step two.")

            // The folder is still blocked, and the approved version works all the same.
            XCTAssertEqual(try contents(root), snapshot, blocked)
            XCTAssertEqual(keychain.rawValue(for: account("alpha")), before.revision.combinedDigest)
            let kept = try await makeStore().readVerified(name: "alpha")
            XCTAssertEqual(kept, before)
            try assertNoWorkingFiles()

            chmod(path, 0o700)
            let store = makeStore()
            let saved = try await store.update(base: try await store.editBase(name: "alpha"), markdown: second, assignments: .empty)
            XCTAssertEqual(saved.revision.revision, 3)
        }
    }

    func testBlockedFolderOrRecordLeavesANeverApprovedDraftAsItWas() async throws {
        for blocked in ["items", "revisions"] {
            try? FileManager.default.removeItem(at: root)
            keychain = FakeSkillIntegrityKeychain()
            try await makeStore().approve(markdown: first)
            keychain.remove(account: account("alpha"))
            let snapshot = try contents(root)
            let path = root.appendingPathComponent(blocked).path
            let store = makeStore(hook: { _ in chmod(path, 0o500) })
            let base = try await store.editBase(name: "alpha")
            await assertThrows(.writeFailed("replace")) { try await store.update(base: base, markdown: self.second, assignments: .empty) }
            XCTAssertEqual(try contents(root), snapshot, blocked)
            XCTAssertNil(keychain.rawValue(for: account("alpha")))
            try assertNoWorkingFiles()
            chmod(path, 0o700)
        }
    }

    func testUndoThatCannotFinishNeverShowsAMixtureAsApproved() async throws {
        // The new folder is in, and then the disk refuses both the record and the way back.
        try await seed()
        let items = root.appendingPathComponent("items").path, revisions = root.appendingPathComponent("revisions").path
        var store = makeStore(step: { if $0 == .folderInPlace { chmod(items, 0o500); chmod(revisions, 0o500) } })
        var base = try await store.editBase(name: "alpha")
        await assertThrows(.restoreFailed("alpha")) { try await store.update(base: base, markdown: self.second, assignments: .empty) }
        let mixed = try await makeStore().list()
        XCTAssertNil(mixed.first { $0.name == "alpha" }?.snapshot)
        chmod(items, 0o700)
        chmod(revisions, 0o700)
        let restored = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(restored.revision.revision, 2)
        XCTAssertEqual(restored.document.rawMarkdown, first)
        try assertNoWorkingFiles()

        // The Keychain refuses the way back, so the new version is the one that counts.
        let keychain = self.keychain!
        store = makeStore(step: { if $0 == .confirmed { chmod(items, 0o500); keychain.changeFailure = errSecAuthFailed } })
        base = try await store.editBase(name: "alpha")
        await assertThrows(.verificationPending) { try await store.update(base: base, markdown: self.second, assignments: .empty) }
        keychain.changeFailure = nil
        chmod(items, 0o700)
        let finished = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(finished.revision.revision, 3)
        XCTAssertEqual(finished.document.rawMarkdown, second)
        try assertNoWorkingFiles()
    }

    /// The disk and the Keychain value as a process killed at `step` would leave them, in a library of its own.
    private func interrupted(at step: SkillChangeStep, blocking blocked: String? = nil) async throws -> (root: URL, keychain: FakeSkillIntegrityKeychain) {
        let copy = temp.appendingPathComponent("Crash-\(UUID().uuidString)", isDirectory: true)
        let left = FakeSkillIntegrityKeychain()
        let source = root!, keychain = self.keychain!, accounts = ["alpha", "beta"].map { account($0) }
        let store = makeStore(hook: { _ in if let blocked { chmod(source.appendingPathComponent(blocked).path, 0o500) } }, step: {
            guard $0 == step else { return }
            try? FileManager.default.copyItem(at: source, to: copy)
            for account in accounts { if let value = keychain.rawValue(for: account) { left.seed(value, account: account) } }
        })
        _ = try? await store.update(base: try await store.editBase(name: "alpha"), markdown: second, assignments: .empty)
        for name in ["items", "revisions"] {
            chmod(source.appendingPathComponent(name).path, 0o700)
            chmod(copy.appendingPathComponent(name).path, 0o700)
        }
        return (copy, left)
    }

    func testProcessKilledAtAnyStepEndsWithOneWholeVersion() async throws {
        let cases: [(SkillChangeStep, String?, Int)] = [
            (.prepared, nil, 2), (.confirmed, nil, 3), (.folderInPlace, nil, 3), (.recordInPlace, nil, 3),
            // Killed while the change was being taken back.
            (.confirmationRestored, "items", 2), (.confirmationRestored, "revisions", 2),
        ]
        for (step, blocked, revision) in cases {
            try? FileManager.default.removeItem(at: root)
            keychain = FakeSkillIntegrityKeychain()
            try await seed()
            let left = try await interrupted(at: step, blocking: blocked)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: left.root.appendingPathComponent("pending").path), ["alpha"], "\(step)")
            let settled = try await SkillLibraryStore(root: left.root, keychain: left.keychain).readVerified(name: "alpha")
            XCTAssertEqual(settled.revision.revision, revision, "\(step) \(blocked ?? "")")
            XCTAssertEqual(settled.document.rawMarkdown, revision == 3 ? second : first)
            XCTAssertEqual(settled.filesByPath["references/deep/guide.md"], guide)
            XCTAssertEqual(settled.filesByPath["assets/image.png"], image)
            for name in ["pending", "staging"] {
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: left.root.appendingPathComponent(name).path), [], "\(step)")
            }
        }
    }

    func testTheOnlyApprovedCopyWaitingInPendingIsNeverMovedAway() async throws {
        // First the approved folder waits, then only its record does.
        for (step, blocked) in [(SkillChangeStep.confirmed, "items"), (.folderInPlace, "revisions")] {
            root = temp.appendingPathComponent("Library-\(blocked)", isDirectory: true)
            keychain = FakeSkillIntegrityKeychain()
            try await seed()
            let left = try await interrupted(at: step)
            root = left.root
            keychain = left.keychain
            let path = root.appendingPathComponent(blocked).path
            chmod(path, 0o500)
            defer { chmod(path, 0o700) }
            let store = makeStore()
            let base = try await store.editBase(name: "alpha")
            XCTAssertFalse(base.isVerified)
            let before = try contents(root)
            await assertThrows(.restoreFailed("alpha")) { try await store.update(base: base, markdown: self.first, assignments: .empty) }
            await assertThrows(.restoreFailed("alpha")) { try await store.remove(base: base) }
            XCTAssertEqual(try contents(root), before, blocked)
            chmod(path, 0o700)
            let settled = try await store.readVerified(name: "alpha")
            XCTAssertEqual(settled.revision.revision, 3, blocked)
        }
    }

    func testRemovingAForeignLookAlikeLeavesTheWaitingChangeAlone() async throws {
        try await seed()
        let left = try await interrupted(at: .confirmed)
        root = left.root
        keychain = left.keychain
        try FileManager.default.removeItem(at: item("alpha"))
        try FileManager.default.createDirectory(at: item("Alpha"), withIntermediateDirectories: true)
        try Data("Foreign".utf8).write(to: item("Alpha/SKILL.md"))
        let pending = root.appendingPathComponent("pending"), items = root.appendingPathComponent("items").path
        let waiting = try contents(pending)
        // Blocked while it is read, so that the waiting change can't be completed first.
        chmod(items, 0o500)
        let base = try await makeStore().editBase(name: "Alpha")
        let store = makeStore(hook: { _ in chmod(items, 0o700) })
        try await store.remove(base: base)
        XCTAssertEqual(try contents(pending), waiting)
        let settled = try await store.readVerified(name: "alpha")
        XCTAssertEqual(settled.revision.revision, 3)
    }

    func testCleanupAfterAFailureKeepsReplacedFiles() async throws {
        let before = try await seed()
        let staging = root.appendingPathComponent("staging")
        let foreign = Data("Someone else's\n".utf8)
        let store = makeStore(hook: { _ in
            for change in (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? [] {
                let file = change.appendingPathComponent("folder/SKILL.md")
                try? FileManager.default.removeItem(at: file)
                try? foreign.write(to: file)
            }
        })
        let base = try await store.editBase(name: "alpha")
        await assertThrows(.writeFailed("staged")) { try await store.update(base: base, markdown: self.second, assignments: .empty) }
        let left = try contents(staging)
        XCTAssertEqual(left.filter { $0.key.hasSuffix("SKILL.md") }.map(\.value), [foreign])
        XCTAssertTrue(left.keys.allSatisfy { $0.hasPrefix("kept-") && !$0.hasSuffix(".md") || $0.hasSuffix("folder/SKILL.md") }, "\(left.keys)")
        let kept = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(kept, before)
    }

    func testShortWriteCleansOnlyTheBytesActuallyWritten() async throws {
        let before = try await seed()
        let target = temp.appendingPathComponent("Export")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let store = SkillLibraryStore(root: root, keychain: keychain, writeBytes: { fd, bytes, count in
            guard count > 3 else { errno = ENOSPC; return -1 }
            return Darwin.write(fd, bytes, count - 3)
        })
        let base = try await store.editBase(name: "alpha")
        do {
            try await store.update(base: base, markdown: second, assignments: .empty)
            XCTFail("expected short write")
        } catch SkillLibraryError.writeFailed {}
        try assertNoWorkingFiles()
        await assertThrows(.exportFailed) {
            try await store.export(name: "alpha", expectedDigest: before.revision.combinedDigest, to: target)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        let kept = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(kept, before)
    }

    func testCleanupKeepsFilesShortenedAfterTheWriteFinished() async throws {
        let before = try await seed()
        let target = temp.appendingPathComponent("Export")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let store = makeStore(hook: { _ in
            guard let copy = try? FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil).first else { return }
            let file = copy.appendingPathComponent("references/deep/guide.md")
            try? Data("Gui".utf8).write(to: file)
        })
        await assertThrows(.exportCleanupFailed) {
            try await store.export(name: "alpha", expectedDigest: before.revision.combinedDigest, to: target)
        }
        XCTAssertEqual(try contents(target).map(\.value), [Data("Gui".utf8)])
        let staging = root.appendingPathComponent("staging")
        let edit = makeStore(hook: { _ in
            guard let copy = try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil).first else { return }
            try? Data("{".utf8).write(to: copy.appendingPathComponent("revision.json"))
        })
        let base = try await edit.editBase(name: "alpha")
        await assertThrows(.writeFailed("staged")) {
            try await edit.update(base: base, markdown: self.second, assignments: .empty)
        }
        XCTAssertEqual(try contents(staging).map(\.value), [Data("{".utf8)])
        let current = try await edit.readVerified(name: "alpha")
        XCTAssertEqual(current, before)
    }

    func testChangeUnderneathIsRefusedAndKept() async throws {
        try await seed()
        let file = item("alpha/references/deep/guide.md")
        let other = Data("Changed by someone\n".utf8)
        let store = makeStore(hook: { _ in try? other.write(to: file) })
        let base = try await store.editBase(name: "alpha")
        let confirmation = keychain.rawValue(for: account("alpha"))
        await assertThrows(.changedUnderneath("alpha")) { try await store.update(base: base, markdown: self.second, assignments: .empty) }
        XCTAssertEqual(try contents(item("alpha")), ["SKILL.md": Data(first.utf8), "references/deep/guide.md": other, "assets/image.png": image])
        XCTAssertEqual(keychain.rawValue(for: account("alpha")), confirmation)
        await assertThrows(.changedUnderneath("alpha")) { try await store.remove(base: base) }
        XCTAssertEqual(try contents(item("alpha"))["references/deep/guide.md"], other)
        try assertNoWorkingFiles()
    }

    func testSecondCopyOfTheAppIsRefused() async throws {
        try await seed()
        let store = makeStore()
        let base = try await store.editBase(name: "alpha")
        let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        await assertThrows(.busy) { try await store.update(base: base, markdown: self.second, assignments: .empty) }
        await assertThrows(.busy) { try await store.remove(base: base) }
        Darwin.close(fd)
        let kept = try await store.readVerified(name: "alpha")
        XCTAssertEqual(kept.revision.revision, 2)
    }

    // MARK: - Drafts left behind by an interrupted first save

    func testDraftLeftByAnInterruptedFirstSaveCanBeReviewedAndApproved() async throws {
        for hasRevision in [false, true] {
            try? FileManager.default.removeItem(at: root)
            keychain = FakeSkillIntegrityKeychain()
            try await makeStore().approve(markdown: first)
            keychain.remove(account: account("alpha"))
            if !hasRevision { try FileManager.default.removeItem(at: root.appendingPathComponent("revisions/alpha.json")) }

            let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in })
            await library.reload()
            XCTAssertEqual(library.selectedEntry?.status, .draft(hasRevision ? .keychainMissing : .missingRevision))
            await library.beginEditing()
            XCTAssertTrue(library.advanceDraftToReview())
            XCTAssertEqual(library.draft?.comparison?.source, .neverApproved)
            XCTAssertEqual(library.draft?.comparison?.files.map(\.kind), [.added])
            let saved = await library.approveDraft()
            XCTAssertTrue(saved, library.draft?.errorMessage ?? "")
            XCTAssertEqual(library.selectedEntry?.isVerified, true)
            try assertNoWorkingFiles()
        }
    }

    func testDraftLeftByAnInterruptedFirstSaveCanBeRemovedAndTheNameReused() async throws {
        let store = makeStore()
        try await store.approve(markdown: first)
        keychain.remove(account: account("alpha"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("revisions/alpha.json"))
        let erased = try await store.remove(base: try await store.editBase(name: "alpha"))
        XCTAssertTrue(erased)
        let again = try await store.approve(markdown: second)
        XCTAssertEqual(again.revision.revision, 1)
    }

    func testFailedApprovalOfADraftLeavesItUntouched() async throws {
        try await makeStore().approve(markdown: first)
        keychain.remove(account: account("alpha"))
        let before = try contents(root)
        let store = makeStore()
        let base = try await store.editBase(name: "alpha")
        keychain.addFailure = errSecAuthFailed
        await assertThrows(.keychainWriteFailed) { try await store.update(base: base, markdown: self.second, assignments: .empty) }
        XCTAssertEqual(try contents(root), before)
        try assertNoWorkingFiles()
    }

    // MARK: - Removing

    func testRemovalTakesOnlyTheConfirmedSkill() async throws {
        try await seed()
        let neighbor = try await makeStore().readVerified(name: "beta")
        let neighborFile = try contents(item("beta"))
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in })
        await library.reload()
        library.select(name: "alpha")
        await library.requestRemoval()
        let request = try XCTUnwrap(library.removal)
        XCTAssertEqual(request.base.name, "alpha")
        XCTAssertEqual(request.base.revision?.revision, 2)
        // Asking alone, and saying no, leaves everything in place.
        library.removal = nil
        XCTAssertFalse(library.showsRemovalAlert)
        await library.confirmRemoval(request)
        let kept = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(kept.revision.revision, 2, "An answer after Cancel does nothing")

        // Neither does an answer to a question asked before another skill was chosen.
        await library.requestRemoval()
        let abandoned = try XCTUnwrap(library.removal)
        library.select(name: "beta")
        XCTAssertNil(library.removal)
        library.select(name: "alpha")
        await library.confirmRemoval(abandoned)
        XCTAssertEqual(library.items.map(\.name), ["alpha", "beta"])

        // A newer question replaces the older one.
        await library.requestRemoval()
        await library.confirmRemoval(request)
        let asked = try XCTUnwrap(library.removal)
        XCTAssertTrue(FileManager.default.fileExists(atPath: item("alpha").path))

        // SwiftUI may close the alert before it runs the button.
        library.showsRemovalAlert = false
        await library.confirmRemoval(asked)
        XCTAssertNil(library.problem)
        XCTAssertEqual(library.items.map(\.name), ["beta"])
        XCTAssertNil(keychain.rawValue(for: account("alpha")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: item("alpha").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("revisions/alpha.json").path))
        let after = try await makeStore().readVerified(name: "beta")
        XCTAssertEqual(after, neighbor)
        XCTAssertEqual(try contents(item("beta")), neighborFile)
        try assertNoWorkingFiles()
    }

    func testRemovalFailuresKeepTheApprovedVersion() async throws {
        let before = try await seed()
        let snapshot = try contents(root)
        let base = try await makeStore().editBase(name: "alpha")

        keychain.changeFailure = errSecAuthFailed
        await assertThrows(.deleteFailed) { try await self.makeStore().remove(base: base) }
        keychain.changeFailure = nil
        XCTAssertEqual(try contents(root), snapshot)

        for blocked in ["items", "revisions"] {
            let path = root.appendingPathComponent(blocked).path
            await assertThrows(.deleteFailed) { try await self.makeStore(hook: { _ in chmod(path, 0o500) }).remove(base: base) }
            chmod(path, 0o700)
            XCTAssertEqual(try contents(root), snapshot, blocked)
            let kept = try await makeStore().readVerified(name: "alpha")
            XCTAssertEqual(kept, before)
        }
        try assertNoWorkingFiles()
        // A newer revision than the confirmed one stays.
        let store = makeStore()
        try await store.update(base: base, markdown: second, assignments: .empty)
        await assertThrows(.changedUnderneath("alpha")) { try await store.remove(base: base) }
        let newer = try await store.readVerified(name: "alpha")
        XCTAssertEqual(newer.revision.revision, 3)
    }

    func testRemovalThatLosesTheConfirmationAsksForANewApproval() async throws {
        try await seed()
        let items = root.appendingPathComponent("items").path, revisions = root.appendingPathComponent("revisions").path
        let library = SkillLibrary(store: makeStore(hook: { _ in chmod(items, 0o500) }), studioMode: studio, offscreen: true, announce: { _ in })
        await library.reload()
        await library.requestRemoval()
        keychain.addFailure = errSecAuthFailed
        await library.confirmRemoval(try XCTUnwrap(library.removal))
        XCTAssertEqual(library.problem, L10n.format("skills.error.reapproval_needed", "alpha"))
        XCTAssertEqual(library.selectedEntry?.status, .draft(.keychainMissing))
        XCTAssertEqual(try contents(item("alpha")).count, 3)
        chmod(items, 0o700)
        keychain.addFailure = nil
        var store = makeStore()
        let again = try await store.update(base: try await store.editBase(name: "alpha"), markdown: first, assignments: .empty)
        XCTAssertEqual(again.revision.revision, 3)

        // The record can't go back either. Recovery must wait for the disk to accept the record.
        store = makeStore(step: { if $0 == .recordTaken { chmod(items, 0o500); chmod(revisions, 0o500) } })
        let base = try await store.editBase(name: "alpha")
        await assertThrows(.restoreFailed("alpha")) { try await store.remove(base: base) }
        chmod(items, 0o700)
        chmod(revisions, 0o700)
        XCTAssertEqual(keychain.rawValue(for: account("alpha")), base.anchor)
        XCTAssertEqual(try contents(item("alpha")), base.files)
        XCTAssertEqual(try contents(root.appendingPathComponent("pending")).map(\.value), [try XCTUnwrap(base.revisionData)])
        let recovered = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(recovered, again)
        try assertNoWorkingFiles()
        let neighbor = try await makeStore().readVerified(name: "beta")
        XCTAssertEqual(neighbor.revision.revision, 1)
    }

    func testForeignCapitalizationNeverBorrowsTheApprovedRecordInTheLibrary() async throws {
        let saved = try await seed()
        let moved = item("moving")
        try FileManager.default.moveItem(at: item("alpha"), to: moved)
        try FileManager.default.moveItem(at: moved, to: item("Alpha"))
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in })
        await library.reload(select: "Alpha")
        let entry = try XCTUnwrap(library.selectedEntry)
        XCTAssertNil(entry.revision)
        XCTAssertEqual(entry.assignments, .empty)
        await library.requestRemoval()
        let question = try XCTUnwrap(library.removal)
        XCTAssertEqual(question.base.name, "Alpha")
        XCTAssertNil(question.base.anchor)
        await library.confirmRemoval(question)
        XCTAssertNil(library.problem)
        XCTAssertEqual(keychain.rawValue(for: account("alpha")), saved.revision.combinedDigest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("revisions/alpha.json").path))
    }

    func testForeignFolderAndUnsafeEntriesNeverReachANeighborOrALinkTarget() async throws {
        let store = makeStore()
        try await store.approve(markdown: "---\nname: \"beta\"\ndescription: \"Neighbor.\"\n---\nStay.")
        // A folder Hyperglide would never name like this must not take the confirmation of its look-alike.
        try FileManager.default.createDirectory(at: item("Alpha"), withIntermediateDirectories: true)
        try Data(first.utf8).write(to: item("Alpha/SKILL.md"))
        keychain.seed("someone-elses", account: account("alpha"))
        let erased = try await store.remove(base: try await store.editBase(name: "Alpha"))
        XCTAssertTrue(erased)
        XCTAssertEqual(keychain.rawValue(for: account("alpha")), "someone-elses")

        let outside = temp.appendingPathComponent("outside.txt")
        try Data("private".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: item("beta/link.txt"), withDestinationURL: outside)
        await assertThrows(.integrityFailed(.unsafeEntry("symlink:link.txt"))) { _ = try await store.editBase(name: "beta") }
        for bad in ["..", ".", "", "a/b"] {
            await assertThrows(.integrityFailed(.unsafeEntry(bad))) { _ = try await store.editBase(name: bad) }
        }
        XCTAssertEqual(try Data(contentsOf: outside), Data("private".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item("beta/SKILL.md").path))
    }

    // MARK: - Exporting

    func testExportWritesOnlyTheApprovedFolder() async throws {
        try await seed()
        let target = temp.appendingPathComponent("Export", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        var asked: [String] = []
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in },
                                   chooseFolder: { _, name in asked.append(name); return target })
        await library.reload()
        library.select(name: "alpha")
        await library.exportSelected()
        XCTAssertEqual(asked, ["alpha"])
        XCTAssertNil(library.problem)
        XCTAssertNotNil(library.notice)
        let expected = ["alpha/SKILL.md": Data(first.utf8), "alpha/references/deep/guide.md": guide, "alpha/assets/image.png": image]
        XCTAssertEqual(try contents(target), expected)

        // A second export meets the first one and leaves it alone.
        try Data("mine".utf8).write(to: target.appendingPathComponent("alpha/SKILL.md"))
        await library.exportSelected()
        XCTAssertEqual(library.problem, L10n.format("skills.error.export_conflict", "alpha"))
        XCTAssertEqual(try contents(target)["alpha/SKILL.md"], Data("mine".utf8))
        XCTAssertEqual(try contents(target).count, 3)
    }

    func testUnsupportedVolumeIsRefusedBeforeWritingAnyExportFile() async throws {
        let saved = try await seed()
        let target = temp.appendingPathComponent("Export")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let store = makeStore(beforeSync: { _ in XCTFail("No files may be written") })
        await assertThrows(.exportFailed) {
            try await store.export(name: "alpha", expectedDigest: saved.revision.combinedDigest, to: target,
                                   supportsExclusiveRename: { _ in false })
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
    }

    func testChangedDraftMustBeShownAgainBeforeRemoval() async throws {
        try await seed()
        keychain.remove(account: account("alpha"))
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in })
        await library.reload(select: "alpha")
        try Data(second.utf8).write(to: item("alpha/SKILL.md"))
        await library.requestRemoval()
        XCTAssertNil(library.removal)
        XCTAssertEqual(library.problem, L10n.format("skills.error.changed_underneath", "alpha"))
        XCTAssertEqual(library.selectedEntry?.rawMarkdown, second)
        await library.requestRemoval()
        XCTAssertEqual(library.removal?.base.instruction, Data(second.utf8))
    }

    func testExportRefusals() async throws {
        let saved = try await seed()
        let digest = saved.revision.combinedDigest
        let target = temp.appendingPathComponent("Export", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        for inside in [root!, item("beta")] {
            await assertThrows(.exportInsideLibrary) { try await self.makeStore().export(name: "alpha", expectedDigest: digest, to: inside) }
        }
        await assertThrows(.changedUnderneath("alpha")) { try await self.makeStore().export(name: "alpha", expectedDigest: "old", to: target) }
        await assertThrows(.exportFailed) {
            try await self.makeStore().export(name: "alpha", expectedDigest: digest, to: self.temp.appendingPathComponent("missing"))
        }
        await assertThrows(.exportFailed) {
            try await self.makeStore(beforeSync: { if $0 == "guide.md" { throw DiskFailure() } })
                .export(name: "alpha", expectedDigest: digest, to: target)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])

        // Someone creates the folder at the last moment.
        let raced = target.appendingPathComponent("alpha", isDirectory: true)
        await assertThrows(.exportConflict("alpha")) {
            try await self.makeStore(hook: { _ in try? FileManager.default.createDirectory(at: raced, withIntermediateDirectories: false) })
                .export(name: "alpha", expectedDigest: digest, to: target)
        }
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: target.path), ["alpha"])
        try FileManager.default.removeItem(at: raced)

        // A changed attachment is not the approved version.
        try Data("x".utf8).write(to: item("alpha/assets/image.png"))
        await assertThrows(.integrityFailed(.digestMismatch)) { try await self.makeStore().export(name: "alpha", expectedDigest: digest, to: target) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])

        var asked = 0
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in },
                                   chooseFolder: { _, _ in asked += 1; return nil })
        await library.reload()
        await library.exportSelected()
        XCTAssertEqual(asked, 0, "A draft never gets as far as choosing a folder")
        library.select(name: "beta")
        await library.exportSelected()
        XCTAssertEqual(asked, 1)
        XCTAssertNil(library.notice)
        XCTAssertFalse(library.isBusy)
    }

    func testExportChecksVersionAndPlaceAgainBeforeTheFolderAppears() async throws {
        let saved = try await seed()
        let digest = saved.revision.combinedDigest
        let manager = FileManager.default
        let target = temp.appendingPathComponent("Export", isDirectory: true)
        let moved = temp.appendingPathComponent("Moved", isDirectory: true)
        try manager.createDirectory(at: target, withIntermediateDirectories: true)

        // Another folder takes over the chosen path.
        await assertThrows(.exportFailed) {
            try await self.makeStore(hook: { _ in
                try? FileManager.default.moveItem(at: target, to: moved)
                try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            }).export(name: "alpha", expectedDigest: digest, to: target)
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: target.path) + manager.contentsOfDirectory(atPath: moved.path), [])

        // The chosen folder itself ends up inside the library.
        let inside = root.appendingPathComponent("Inside", isDirectory: true)
        await assertThrows(.exportInsideLibrary) {
            try await self.makeStore(hook: { _ in
                try? FileManager.default.moveItem(at: target, to: inside)
                try? FileManager.default.createSymbolicLink(at: target, withDestinationURL: inside)
            }).export(name: "alpha", expectedDigest: digest, to: target)
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: inside.path), [])
        try manager.removeItem(at: target)
        try manager.removeItem(at: inside)
        try manager.createDirectory(at: target, withIntermediateDirectories: true)

        // A replaced file in the working copy survives the cleanup, our own files don't.
        let foreign = Data("Someone else's\n".utf8)
        await assertThrows(.exportCleanupFailed) {
            try await self.makeStore(hook: { _ in
                guard let copy = try? FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil).first else { return }
                let file = copy.appendingPathComponent("references/deep/guide.md")
                try? FileManager.default.removeItem(at: file)
                try? foreign.write(to: file)
            }).export(name: "alpha", expectedDigest: digest, to: target)
        }
        XCTAssertEqual(try contents(target).map(\.value), [foreign])
        for left in try manager.contentsOfDirectory(at: target, includingPropertiesForKeys: nil) { try manager.removeItem(at: left) }

        // A new revision is approved meanwhile.
        let other = makeStore()
        await assertThrows(.changedUnderneath("alpha")) {
            try await self.makeStore(hook: { _ in
                guard let base = try? await other.editBase(name: "alpha") else { return }
                _ = try? await other.update(base: base, markdown: self.second, assignments: .empty)
            }).export(name: "alpha", expectedDigest: digest, to: target)
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: target.path), [])
    }

    func testExportWorksBelowAFolderThatCanBeEnteredButNotListed() async throws {
        let saved = try await seed()
        let closed = temp.appendingPathComponent("Closed", isDirectory: true)
        let target = closed.appendingPathComponent("Export", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        chmod(closed.path, 0o100)
        defer { chmod(closed.path, 0o700) }
        try await makeStore().export(name: "alpha", expectedDigest: saved.revision.combinedDigest, to: target)
        XCTAssertEqual(try contents(target.appendingPathComponent("alpha")), saved.filesByPath)
    }

    func testFailedExportRefreshesAnOutdatedList() async throws {
        try await seed()
        let target = temp.appendingPathComponent("Export", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in }, chooseFolder: { _, _ in target })
        await library.reload()
        XCTAssertEqual(library.selectedEntry?.isVerified, true)
        try Data("x".utf8).write(to: item("alpha/assets/image.png"))
        await library.exportSelected()
        XCTAssertEqual(library.problem, L10n.tr("skills.issue.digest_mismatch"))
        XCTAssertEqual(library.selectedEntry?.status, .draft(.digestMismatch))

        library.select(name: "beta")
        try FileManager.default.removeItem(at: item("beta"))
        await library.exportSelected()
        XCTAssertEqual(library.problem, L10n.format("skills.error.not_found", "beta"))
        XCTAssertEqual(library.items.map(\.name), ["alpha"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
    }

    func testChoiceMadeWhileTheFolderPanelWasOpenCancelsTheExport() async throws {
        try await seed()
        let target = temp.appendingPathComponent("Export", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        var library: SkillLibrary!
        library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in },
                               chooseFolder: { _, _ in library.select(name: "beta"); return target })
        await library.reload()
        library.select(name: "alpha")
        await library.exportSelected()
        XCTAssertNil(library.notice)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
    }

    // MARK: - Keychain adapter

    func testKeychainAdapterChangesAndRemovesOnlyTheExpectedValue() {
        var saved: Data? = Data("one".utf8)
        var changes = 0
        let calls = SecItemCalls(copyMatching: { _, output in
            guard let saved else { return errSecItemNotFound }
            output?.pointee = saved as CFData
            return errSecSuccess
        }, add: { _ in XCTFail("Unexpected add"); return errSecParam }, update: { query, attributes in
            XCTAssertEqual((query as NSDictionary)[kSecAttrAccount] as? String, "test")
            XCTAssertEqual((attributes as NSDictionary).count, 1)
            saved = (attributes as NSDictionary)[kSecValueData] as? Data
            changes += 1
            return errSecSuccess
        }, delete: { query in
            XCTAssertEqual((query as NSDictionary)[kSecAttrAccount] as? String, "test")
            saved = nil
            changes += 1
            return errSecSuccess
        })
        let adapter = KeychainSkillIntegrityStore(calls: calls)
        XCTAssertEqual(adapter.replaceDigest("two", expected: "other", account: "test"), .mismatch)
        XCTAssertEqual(adapter.removeDigest(expected: "other", account: "test"), .mismatch)
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(adapter.replaceDigest("two", expected: "one", account: "test"), .done)
        XCTAssertEqual(adapter.readDigest(account: "test"), .found("two"))
        XCTAssertEqual(adapter.removeDigest(expected: "two", account: "test"), .done)
        XCTAssertEqual(adapter.removeDigest(expected: "two", account: "test"), .mismatch)
        XCTAssertEqual(changes, 2)
    }

    // MARK: - Looks, languages, accessibility

    /// Set `HG_SKILL_PREVIEWS` to a folder to keep the pictures.
    func testRendersEditReviewAndDetailsInBothLanguagesAndLooks() async throws {
        try await seed()
        let store = makeStore()
        let library = SkillLibrary(store: store, studioMode: studio, offscreen: true, announce: { _ in })
        await library.reload()
        await library.beginEditing()
        let edit = try XCTUnwrap(library.draft)
        library.draft?.instructions = "Step two.\n\nInvisible\u{200B} character."
        library.draft?.appsText = "Safari, Finder"
        XCTAssertTrue(library.advanceDraftToReview())
        let review = try XCTUnwrap(library.draft)

        // A picture and a large text changed on disk after the approval.
        library.draft = nil
        try Data([0x89, 0x50, 0, 0xFE]).write(to: item("alpha/assets/image.png"))
        try Data(repeating: 0x61, count: SkillLimits.maxInstructionBytes + 1).write(to: item("alpha/references/deep/guide.md"))
        await library.reload()
        await library.beginEditing()
        XCTAssertTrue(library.advanceDraftToReview())
        let changed = try XCTUnwrap(library.draft)
        let files = try XCTUnwrap(changed.comparison?.files)
        XCTAssertEqual(files.map(\.kind), [.unchanged, .changed, .changed])
        XCTAssertEqual(files.map { $0.previous?.byteCount }, [first.utf8.count, image.count, guide.count])
        XCTAssertEqual(files[1].previous?.sha256, SkillFolderManifest.sha256Hex(image))
        XCTAssertNotEqual(files[1].sha256, files[1].previous?.sha256)
        XCTAssertEqual(changed.comparison?.previews["references/deep/guide.md"], .tooLarge)

        let previousStyle = AppearanceStore.shared.style
        let previousAppearance = NSApp.appearance
        defer {
            AppearanceStore.shared.set(previousStyle)
            NSApp.appearance = previousAppearance
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appearance)
            for language in [InterfaceLanguage.polish, .english] {
                AppLocalization.shared.setSelection(language)
                for size in [CGSize(width: 800, height: 526), CGSize(width: 640, height: 420)] {
                    let suffix = "\(appearance == .aqua ? "light" : "dark")-\(language == .polish ? "pl" : "en")-\(Int(size.width))"
                    library.draft = nil
                    try render(SkillLibraryView(library: library), size, "details-\(suffix)")
                    library.draft = edit
                    try render(SkillDraftSheet(library: library), size, "edit-\(suffix)")
                    library.draft = review
                    try render(SkillDraftSheet(library: library), size, "review-\(suffix)")
                    if size.width == 800 {
                        try render(SkillDraftSheet(library: library), CGSize(width: 800, height: 1500), "review-full-\(suffix)")
                        library.draft = changed
                        try render(SkillDraftSheet(library: library), CGSize(width: 800, height: 900), "changed-\(suffix)")
                    }
                }
            }
        }
    }

    func testActionsHaveNamesAndTheWindowStaysHidden() async throws {
        try await seed()
        studio.showConfirmationInCapture = true
        let library = SkillLibrary(store: makeStore(), studioMode: studio, offscreen: true, announce: { _ in })
        await library.reload()
        library.show()
        defer { library.closeWindowForTesting() }
        let window = try XCTUnwrap(library.windowForTesting)
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let names = ["skills.edit.button", "skills.export.button", "skills.remove.button"].map { L10n.tr($0) }
        var missing = names
        for _ in 0..<20 where !missing.isEmpty {
            window.contentView?.layoutSubtreeIfNeeded()
            let texts = AccessibleTexts.all(in: window)
            missing = names.filter { name in !texts.contains { $0.contains(name) } }
            if !missing.isEmpty { try await Task.sleep(for: .milliseconds(60)) }
        }
        XCTAssertEqual(missing, [])
        XCTAssertEqual(window.sharingType, .none)
    }

    private func render<V: View>(_ view: V, _ size: CGSize, _ name: String) throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertGreaterThan(bitmap.pixelsWide, 0)
        guard let folder = ProcessInfo.processInfo.environment["HG_SKILL_PREVIEWS"] else { return }
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}
