import AppKit
import Combine
import os
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// The editor's model list and connection test belong to the account they were answered for (#11): Codex's account
/// revision, the metadata of OpenCode's sign-in file. Stand-ins only: no CLI, no account, no server, and no pauses:
/// replies come when a test resumes them, notices when it posts them on its own notification center.
@MainActor
final class ProviderAccountInvalidationTests: XCTestCase {
    private typealias PendingLists = OSAllocatedUnfairLock<[CheckedContinuation<[String], any Error>]>
    private typealias PendingTests = OSAllocatedUnfairLock<[CheckedContinuation<ModelConnectionTest, Never>]>

    /// What the stand-ins read and answer; shared by the states of one test, like the real tracker and file.
    private final class Accounts: Sendable {
        /// `CodexAccountTracker`'s revision and whether it holds a ChatGPT account.
        let codex: OSAllocatedUnfairLock<(revision: UInt64, signedIn: Bool)>
        let signIn: OSAllocatedUnfairLock<OpenCodeSignInMark>
        let notices = NotificationCenter()

        init(codexRevision: UInt64 = 1, signIn: OpenCodeSignInMark = .absent) {
            codex = OSAllocatedUnfairLock(initialState: (revision: codexRevision, signedIn: codexRevision > 0))
            self.signIn = OSAllocatedUnfairLock(initialState: signIn)
        }

        /// A ChatGPT account read under `revision`, with its notice still on the way (Codex's notice is posted for
        /// the main queue).
        func codexSignsIn(revision: UInt64) { codex.withLock { $0 = (revision: revision, signedIn: true) } }
        /// The account is gone: the tracker goes up a revision and keeps it for the next account.
        func codexSignsOut(revision: UInt64) { codex.withLock { $0 = (revision: revision, signedIn: false) } }
        func openCodeSignsIn(_ mark: OpenCodeSignInMark) { signIn.withLock { $0 = mark } }
    }

    private struct Rig {
        let preset: ModelPreset
        let state: UIProviderSetupState
        let settings: AppSettings
        let keys: APIKeyStore
        let lists: PendingLists
        let tests: PendingTests
        let loaded: OSAllocatedUnfairLock<[[String]]>
        let changes: OSAllocatedUnfairLock<Int>
        let watch: AnyCancellable

        var listCalls: Int { lists.withLock { $0.count } }
        var testCalls: Int { tests.withLock { $0.count } }
    }

    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        super.tearDown()
    }

    private func makeRig(_ preset: ModelPreset, _ accounts: Accounts) -> Rig {
        let suite = "app.hyperglide.tests.account-invalidation.\(UUID().uuidString)"
        suites.append(suite)
        let settings = AppSettings(defaults: InMemoryDefaults(suiteName: suite)!, preferredLanguages: ["en-US"])
        let keys = APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        let lists = PendingLists(initialState: [])
        let tests = PendingTests(initialState: [])
        let state = UIProviderSetupState(
            testConnection: { _ in await withCheckedContinuation { reply in tests.withLock { $0.append(reply) } } },
            listProviderModels: { _, _ in
                try await withCheckedThrowingContinuation { reply in lists.withLock { $0.append(reply) } }
            },
            codexAccount: { accounts.codex.withLock { $0 } },
            openCodeSignIn: { accounts.signIn.withLock { $0 } },
            notifications: accounts.notices)
        if preset.backend == .codex { settings.selectProvider(preset.id) } else { settings.activateAI(model: "sonnet") }
        state.reset(for: preset, settings: settings)
        let changes = OSAllocatedUnfairLock(initialState: 0)
        let watch = state.objectWillChange.sink { _ in changes.withLock { $0 += 1 } }
        return Rig(preset: preset, state: state, settings: settings, keys: keys, lists: lists, tests: tests,
                   loaded: OSAllocatedUnfairLock(initialState: []), changes: changes, watch: watch)
    }

    /// Yields until `condition` holds: the stand-ins and the state's own tasks run meanwhile, no clock involved.
    private func until(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                       _ condition: () -> Bool) async {
        for _ in 0..<20_000 where !condition() { await Task.yield() }
        XCTAssertTrue(condition(), "never happened: \(what)", file: file, line: line)
    }

    /// Lets everything already queued on the main queue run: notices go there (`receive(on:)`).
    private func deliverNotices() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }

    /// Asks for a list, as Refresh models does; the index of its stand-in once it is waiting.
    private func requestList(_ rig: Rig) async -> Int {
        let index = rig.listCalls
        rig.state.refreshDraftModels(for: rig.preset, settings: rig.settings, keys: rig.keys) { names in
            rig.loaded.withLock { $0.append(names) }
        }
        await until("list \(index) asked") { rig.listCalls == index + 1 }
        return index
    }

    private func answerList(_ rig: Rig, _ index: Int, _ result: Result<[String], any Error>) async {
        rig.lists.withLock { $0[index] }.resume(with: result)
        await until("list \(index) answered") { !rig.state.refreshing }
    }

    /// Asks for a test, as Test connection does; the index of its stand-in once it is waiting.
    private func requestTest(_ rig: Rig) async -> Int {
        let index = rig.testCalls
        rig.state.testDraft(for: rig.preset, settings: rig.settings, keys: rig.keys)
        await until("test \(index) asked") { rig.testCalls == index + 1 }
        return index
    }

    private func answerTest(_ rig: Rig, _ index: Int, ok: Bool = true) async {
        rig.tests.withLock { $0[index] }.resume(returning: ModelConnectionTest(ok: ok, firstTokenMs: ok ? 40 : nil,
                                                                               totalMs: 90, message: "answered"))
        await until("test \(index) answered") { !rig.state.testing }
    }

    private var currentCodexModel: String { ModelPreset.codex.defaultModel }
    /// What the list shows once an account change stopped the list or test running.
    private var changedDuringCheck: String { L10n.tr("provider.account.changed_during_check") }
    private var openCodeUnverified: String { L10n.tr("provider.opencode.account_unverified") }

    // MARK: - Codex

    func testAnotherCodexAccountDropsListAndTestBeforeItsNoticeWithoutAskingAgain() async {
        let accounts = Accounts(codexRevision: 1)
        let rig = makeRig(.codex, accounts)
        let model = rig.settings.model
        await answerList(rig, await requestList(rig), .success(["gpt-a1", "gpt-a2"]))
        await answerTest(rig, await requestTest(rig))
        XCTAssertEqual(rig.state.fetchedModels, ["gpt-a1", "gpt-a2"])
        XCTAssertNotNil(rig.state.testResult(for: currentCodexModel))

        // Account A to B while Codex still reports a ChatGPT account, its notice not delivered yet: what the editor
        // and a save check read is already gone, and reading it changed nothing published.
        let changesBefore = rig.changes.withLock { $0 }
        accounts.codexSignsIn(revision: 2)
        XCTAssertEqual(rig.state.fetchedModels, [])
        XCTAssertNil(rig.state.testResult)
        XCTAssertNil(rig.state.testResult(for: currentCodexModel))
        XCTAssertNil(rig.state.listError)
        XCTAssertNil(rig.state.listServer)
        let options = UIProviderSetup(preset: .codex, settings: rig.settings, keys: rig.keys, state: rig.state).modelOptions
        XCTAssertFalse(options.contains("gpt-a1"), "A's models aren't offered")
        XCTAssertEqual(rig.changes.withLock { $0 }, changesBefore, "a read publishes nothing")

        // The notice clears what was kept; the draft's model stays, nothing is listed or tested on its own.
        accounts.notices.post(name: CodexAccountTracker.didChange, object: nil)
        await deliverNotices()
        XCTAssertGreaterThan(rig.changes.withLock { $0 }, changesBefore)
        XCTAssertEqual(rig.settings.model, model)
        XCTAssertEqual(rig.listCalls, 1)
        XCTAssertEqual(rig.testCalls, 1)

        // B's own list stays through a notice repeated for the same sign-in.
        await answerList(rig, await requestList(rig), .success(["gpt-b1"]))
        accounts.notices.post(name: CodexAccountTracker.didChange, object: nil)
        accounts.notices.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await deliverNotices()
        XCTAssertEqual(rig.state.fetchedModels, ["gpt-b1"])
        XCTAssertEqual(rig.listCalls, 2)
    }

    func testLateRepliesForTheEarlierAccountNeverComeBack() async {
        let accounts = Accounts(codexRevision: 1)
        let rig = makeRig(.codex, accounts)
        let list = await requestList(rig)
        let test = await requestTest(rig)

        // Both replies come after the sign-in and before its notice: neither is shown, nor picks a model.
        accounts.codexSignsIn(revision: 2)
        await answerList(rig, list, .success(["gpt-a1"]))
        XCTAssertEqual(rig.state.fetchedModels, [])
        XCTAssertEqual(rig.state.listError, changedDuringCheck, "the stopped check says why, no refusal")
        XCTAssertNil(rig.state.listFailure)
        XCTAssertTrue(rig.loaded.withLock { $0.isEmpty }, "no model is picked from A's list")
        XCTAssertFalse(rig.state.testing)
        rig.tests.withLock { $0[test] }.resume(returning: ModelConnectionTest(ok: true, firstTokenMs: 40, totalMs: 90,
                                                                              message: "answered for A"))
        await deliverNotices()
        XCTAssertNil(rig.state.testResult)

        // The notice, late too, restores nothing.
        accounts.notices.post(name: CodexAccountTracker.didChange, object: nil)
        await deliverNotices()
        XCTAssertEqual(rig.state.fetchedModels, [])
        XCTAssertNil(rig.state.testResult)
        XCTAssertEqual(rig.state.listError, changedDuringCheck)

        // A refusal answered for B after C signed in doesn't hold C back.
        let refused = await requestList(rig)
        accounts.codexSignsIn(revision: 3)
        await answerList(rig, refused, .failure(ModelListingError(message: "refused", reason: .accessDenied)))
        XCTAssertEqual(rig.state.listError, changedDuringCheck, "B's refusal isn't shown for C")
        XCTAssertNil(rig.state.listFailure)
        XCTAssertEqual(rig.listCalls, 2)
        XCTAssertEqual(rig.testCalls, 1)
    }

    func testCodexFirstAccountReadKeepsItsOwnListAndDropsTheEarlierNotSignedIn() async {
        // Before any account: "not signed in" is about no account, and goes once one is read.
        let before = Accounts(codexRevision: 0)
        let signedOut = makeRig(.codex, before)
        await answerList(signedOut, await requestList(signedOut), .failure(ModelListingError(message: "Codex isn't signed in.")))
        XCTAssertEqual(signedOut.state.listError, "Codex isn't signed in.")
        before.codexSignsIn(revision: 1)
        XCTAssertNil(signedOut.state.listError)

        // A list's own first read (0 to 1) is the account it began with: its notice, even ahead of the reply,
        // doesn't stop it, and the fresh list stays once it comes. The "not signed in" kept from before that read
        // is gone from the moment it was made, and doesn't come back with the list.
        let first = Accounts(codexRevision: 0)
        let rig = makeRig(.codex, first)
        await answerList(rig, await requestList(rig), .failure(ModelListingError(message: "Codex isn't signed in.")))
        XCTAssertEqual(rig.state.listError, "Codex isn't signed in.")
        let list = await requestList(rig)
        first.codexSignsIn(revision: 1)
        XCTAssertNil(rig.state.listError)
        first.notices.post(name: CodexAccountTracker.didChange, object: nil)
        await deliverNotices()
        XCTAssertTrue(rig.state.refreshing, "the request goes on")
        XCTAssertNil(rig.state.listError)
        await answerList(rig, list, .success(["gpt-a1"]))
        XCTAssertEqual(rig.state.fetchedModels, ["gpt-a1"])
        XCTAssertNil(rig.state.listError)
        XCTAssertEqual(rig.loaded.withLock { $0 }, [["gpt-a1"]])
        first.notices.post(name: CodexAccountTracker.didChange, object: nil)
        await deliverNotices()
        XCTAssertEqual(rig.state.fetchedModels, ["gpt-a1"])

        // The next account is another one.
        first.codexSignsIn(revision: 2)
        XCTAssertEqual(rig.state.fetchedModels, [])
    }

    func testARequestQueuedBeforeAnotherAccountNeverGoesOut() async {
        let accounts = Accounts(codexRevision: 1)
        let rig = makeRig(.codex, accounts)

        // Clicked under A; B signs in before the main actor runs either request: neither is sent.
        rig.state.testDraft(for: .codex, settings: rig.settings, keys: rig.keys)
        rig.state.refreshDraftModels(for: .codex, settings: rig.settings, keys: rig.keys)
        XCTAssertTrue(rig.state.testing)
        XCTAssertTrue(rig.state.refreshing)
        accounts.codexSignsIn(revision: 2)
        await until("both requests stood down") { !rig.state.testing && !rig.state.refreshing }
        XCTAssertEqual(rig.testCalls, 0)
        XCTAssertEqual(rig.listCalls, 0)
        XCTAssertNil(rig.state.testResult)
        XCTAssertEqual(rig.state.fetchedModels, [])
        XCTAssertEqual(rig.state.listError, changedDuringCheck)

        // Asked again, under B: they go out, and the notice gives way to the answer.
        await answerList(rig, await requestList(rig), .success(["gpt-b1"]))
        XCTAssertEqual(rig.state.fetchedModels, ["gpt-b1"])
        XCTAssertNil(rig.state.listError)

        // A first account read, or a sign-in on the revision a sign-out kept, made by something else between the
        // click and the start is no account this request found: it isn't sent either.
        await assertNothingGoesOut(Accounts(codexRevision: 0), "first read before the start") { accounts in
            accounts.codexSignsIn(revision: 1)
        }
        let reserved = Accounts(codexRevision: 2)
        reserved.codexSignsOut(revision: 2)
        await assertNothingGoesOut(reserved, "sign-in on the kept revision before the start") { accounts in
            accounts.codexSignsIn(revision: 2)
        }
    }

    /// Clicks Test connection and Refresh models, changes the account before either task runs, and checks that
    /// neither stand-in was called.
    private func assertNothingGoesOut(_ accounts: Accounts, _ what: String, file: StaticString = #filePath,
                                      line: UInt = #line, change: (Accounts) -> Void) async {
        let rig = makeRig(.codex, accounts)
        rig.state.testDraft(for: .codex, settings: rig.settings, keys: rig.keys)
        rig.state.refreshDraftModels(for: .codex, settings: rig.settings, keys: rig.keys)
        XCTAssertTrue(rig.state.testing && rig.state.refreshing, what, file: file, line: line)
        change(accounts)
        await until(what, file: file, line: line) { !rig.state.testing && !rig.state.refreshing }
        XCTAssertEqual(rig.testCalls, 0, what, file: file, line: line)
        XCTAssertEqual(rig.listCalls, 0, what, file: file, line: line)
        XCTAssertEqual(rig.state.listError, changedDuringCheck, what, file: file, line: line)
    }

    func testASignInOnTheRevisionASignOutKeptDropsTheNoSessionResult() async {
        let accounts = Accounts(codexRevision: 1)
        let rig = makeRig(.codex, accounts)
        await answerList(rig, await requestList(rig), .success(["gpt-a1"]))
        await answerTest(rig, await requestTest(rig))

        // The list finds the sign-out itself: the tracker goes up a revision before the reply, which still shows,
        // and the account's earlier list and test don't stay beside it.
        let list = await requestList(rig)
        accounts.codexSignsOut(revision: 2)
        await answerList(rig, list, .failure(ModelListingError(message: "Codex isn't signed in.")))
        XCTAssertEqual(rig.state.listError, "Codex isn't signed in.")
        XCTAssertEqual(rig.state.fetchedModels, [])
        XCTAssertNil(rig.state.testResult)
        await answerTest(rig, await requestTest(rig), ok: false)
        XCTAssertEqual(rig.state.testResult(for: currentCodexModel)?.ok, false)

        // Signed in again on that same revision (`.notSignedIn` to `.chatGPT`): the results about no session go,
        // before the notice and without it confirming anything or asking again.
        accounts.codexSignsIn(revision: 2)
        XCTAssertNil(rig.state.listError)
        XCTAssertNil(rig.state.testResult)
        accounts.notices.post(name: CodexAccountTracker.didChange, object: nil)
        await deliverNotices()
        XCTAssertNil(rig.state.listError)
        XCTAssertEqual(rig.listCalls, 2)
        XCTAssertEqual(rig.testCalls, 2)

        // The signed-in account's own list counts.
        await answerList(rig, await requestList(rig), .success(["gpt-c1"]))
        XCTAssertEqual(rig.state.fetchedModels, ["gpt-c1"])
        XCTAssertNil(rig.state.listError)
    }

    func testAnErrorOfAnEarlierAccountNeverShowsForTheNextOne() async {
        let accounts = Accounts(codexRevision: 1)
        let rig = makeRig(.codex, accounts)
        await answerList(rig, await requestList(rig), .success(["gpt-a1"]))

        // Asked under A; A to B, then B signs out, before the reply and any notice: A's refusal says nothing about
        // B's sign-out, and A's list goes too.
        let list = await requestList(rig)
        accounts.codexSignsIn(revision: 2)
        accounts.codexSignsOut(revision: 3)
        await answerList(rig, list, .failure(ModelListingError(message: "refused", reason: .accessDenied)))
        XCTAssertEqual(rig.state.listError, changedDuringCheck, "A's refusal isn't shown")
        XCTAssertNil(rig.state.listFailure)
        XCTAssertEqual(rig.state.fetchedModels, [])

        // The same for a failed test of A, answered after both changes.
        let accountsB = Accounts(codexRevision: 1)
        let rigB = makeRig(.codex, accountsB)
        let lateTest = await requestTest(rigB)
        accountsB.codexSignsIn(revision: 2)
        accountsB.codexSignsOut(revision: 3)
        await answerTest(rigB, lateTest, ok: false)
        XCTAssertNil(rigB.state.testResult)
        XCTAssertNil(rigB.state.testResult(for: currentCodexModel))
        XCTAssertEqual(rigB.state.listError, changedDuringCheck)
        XCTAssertEqual(rigB.testCalls, 1)
    }

    func testANoticeThatStopsARunningCheckSaysSoAndALateReplyDoesntCoverIt() async {
        let accounts = Accounts(codexRevision: 1)
        let rig = makeRig(.codex, accounts)
        let list = await requestList(rig)

        // B's notice arrives while A's list runs: the request stops with the notice, nothing is asked again.
        accounts.codexSignsIn(revision: 2)
        accounts.notices.post(name: CodexAccountTracker.didChange, object: nil)
        await deliverNotices()
        XCTAssertFalse(rig.state.refreshing)
        XCTAssertEqual(rig.state.listError, changedDuringCheck)

        // A's reply, late, neither shows nor replaces the notice.
        rig.lists.withLock { $0[list] }.resume(returning: ["gpt-a1"])
        await deliverNotices()
        XCTAssertEqual(rig.state.fetchedModels, [])
        XCTAssertEqual(rig.state.listError, changedDuringCheck)
        XCTAssertEqual(rig.listCalls, 1)

        // Closing the editor (or another provider) is no interruption: no notice is left.
        rig.state.cancelPendingOperations()
        XCTAssertNil(rig.state.listError)
    }

    // MARK: - OpenCode and services kept apart

    func testOpenCodeWithoutASignInFileListsAndAnEqualMarkConfirmsNothing() async {
        let accounts = Accounts(signIn: .absent)
        let rig = makeRig(.opencode, accounts)
        rig.settings.setRememberedModel("opencode/mimo-v2.6-flash-free", for: ModelPreset.opencode.id)
        func availability() -> LocalModelAvailability {
            rig.state.localModelAvailability(for: .opencode, settings: rig.settings)
        }

        // No file before or after the manual list (a model without an account): the list counts.
        await answerList(rig, await requestList(rig), .success(["mimo-v2.6-flash-free"]))
        XCTAssertEqual(availability(), .listed("mimo-v2.6-flash-free"))
        accounts.notices.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await deliverNotices()
        XCTAssertEqual(availability(), .listed("mimo-v2.6-flash-free"), "unchanged, and still only listed: no session")

        // A sign-in in a terminal shows in the file: the list goes at once, and coming back asks nothing.
        accounts.openCodeSignsIn(.present(device: 1, inode: 7, size: 120, seconds: 1_000, nanoseconds: 0))
        XCTAssertEqual(availability(), .notChecked)
        accounts.notices.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await deliverNotices()
        XCTAssertEqual(availability(), .notChecked)
        XCTAssertEqual(rig.listCalls, 1)
        XCTAssertEqual(rig.testCalls, 0)

        // A list during which the file changed again is dropped; the next one counts.
        let late = await requestList(rig)
        accounts.openCodeSignsIn(.present(device: 1, inode: 7, size: 160, seconds: 2_000, nanoseconds: 0))
        await answerList(rig, late, .success(["mimo-v2.6-flash-free"]))
        XCTAssertEqual(availability(), .notChecked)
        XCTAssertEqual(rig.state.listError, changedDuringCheck)
        await answerList(rig, await requestList(rig), .success(["mimo-v2.6-flash-free"]))
        XCTAssertEqual(availability(), .listed("mimo-v2.6-flash-free"))
    }

    func testAnOpenCodeSignInFileThatCantBeLookedAtIsNoProofAndSendsNothing() async {
        let accounts = Accounts(signIn: .absent)
        let rig = makeRig(.opencode, accounts)
        rig.settings.setRememberedModel("opencode/mimo-v2.6-flash-free", for: ModelPreset.opencode.id)
        func availability() -> LocalModelAvailability {
            rig.state.localModelAvailability(for: .opencode, settings: rig.settings)
        }
        await answerList(rig, await requestList(rig), .success(["mimo-v2.6-flash-free"]))
        XCTAssertEqual(availability(), .listed("mimo-v2.6-flash-free"))

        // The file can't be looked at any more: the earlier success doesn't stay.
        accounts.openCodeSignsIn(.unknown)
        XCTAssertEqual(availability(), .notChecked)
        XCTAssertEqual(rig.state.fetchedModels, [])

        // Nor is anything sent while it can't: unknown twice is no continuity. Each attempt says why.
        rig.state.refreshDraftModels(for: .opencode, settings: rig.settings, keys: rig.keys)
        await until("list stood down") { !rig.state.refreshing }
        rig.state.testDraft(for: .opencode, settings: rig.settings, keys: rig.keys)
        await until("test stood down") { !rig.state.testing }
        XCTAssertEqual(rig.listCalls, 1)
        XCTAssertEqual(rig.testCalls, 0)
        XCTAssertEqual(rig.state.listError, openCodeUnverified)
        accounts.notices.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await deliverNotices()
        XCTAssertEqual(rig.state.listError, openCodeUnverified, "coming back tries nothing and keeps the reason")
        XCTAssertEqual(rig.listCalls, 1)

        // A list running when the file stops being readable is stopped the same way.
        accounts.openCodeSignsIn(.absent)
        let running = await requestList(rig)
        accounts.openCodeSignsIn(.unknown)
        await answerList(rig, running, .success(["mimo-v2.6-flash-free"]))
        XCTAssertEqual(availability(), .notChecked)
        XCTAssertEqual(rig.state.listError, openCodeUnverified)

        // Repaired: the user's own new list counts again.
        accounts.openCodeSignsIn(.absent)
        await answerList(rig, await requestList(rig), .success(["mimo-v2.6-flash-free"]))
        XCTAssertEqual(availability(), .listed("mimo-v2.6-flash-free"))
        XCTAssertNil(rig.state.listError)
    }

    func testEachServiceKeepsItsListThroughAnotherServicesSignIn() async {
        let accounts = Accounts(codexRevision: 1, signIn: .absent)
        let codex = makeRig(.codex, accounts)
        let openCode = makeRig(.opencode, accounts)
        await answerList(codex, await requestList(codex), .success(["gpt-a1"]))
        await answerList(openCode, await requestList(openCode), .success(["mimo-v2.6-flash-free"]))

        // Another Codex account: OpenCode's list stays.
        accounts.codexSignsIn(revision: 2)
        accounts.notices.post(name: CodexAccountTracker.didChange, object: nil)
        await deliverNotices()
        XCTAssertEqual(codex.state.fetchedModels, [])
        XCTAssertEqual(openCode.state.fetchedModels, ["mimo-v2.6-flash-free"])

        // An OpenCode sign-in: Codex's new list stays.
        await answerList(codex, await requestList(codex), .success(["gpt-b1"]))
        accounts.openCodeSignsIn(.present(device: 1, inode: 9, size: 80, seconds: 3_000, nanoseconds: 0))
        accounts.notices.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await deliverNotices()
        XCTAssertEqual(openCode.state.fetchedModels, [])
        XCTAssertEqual(codex.state.fetchedModels, ["gpt-b1"])
        XCTAssertEqual(codex.listCalls + openCode.listCalls, 3, "notices ask for nothing")
    }
}
