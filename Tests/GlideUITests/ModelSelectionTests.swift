import Foundation
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// The quick model choice (`AppSettings.requestModelSelection`) and the one activation rule
/// (`activationBusyProblem`) with a readiness check that answers only when the test says so.
@MainActor
final class ModelSelectionTests: XCTestCase {
    private var suites: [String] = []
    private var previousSharedLocalization = (selection: InterfaceLanguage.system, language: ResolvedInterfaceLanguage.english)
    private var previousL10nLocalization = (selection: InterfaceLanguage.system, language: ResolvedInterfaceLanguage.english)
    private var readiness: DeferredReadiness!
    /// Codex's account mark as the deferred services report it (no request, no real tracker).
    private var codexAccount: AccountBox!

    override func setUp() async throws {
        previousSharedLocalization = (AppLocalization.shared.selection, AppLocalization.shared.language)
        previousL10nLocalization = (L10n.currentSelection, L10n.currentLanguage)
        readiness = DeferredReadiness()
        codexAccount = AccountBox()
    }

    override func tearDown() async throws {
        // Every check still waiting is answered, so no continuation is left behind.
        readiness.resumeAll()
        readiness = nil
        for suite in suites {
            InMemoryDefaults().removePersistentDomain(forName: suite)
        }
        suites = []
        AppLocalization.shared.setSelection(previousSharedLocalization.selection,
                                            preferredLanguages: [previousSharedLocalization.language.rawValue])
        L10n.setSelection(previousL10nLocalization.selection,
                          preferredLanguages: [previousL10nLocalization.language.rawValue])
    }

    private static let target = "openai/gpt-5.4-mini"

    /// Isolated preferences, AI active on Claude Code's Sonnet, the deferred check, no task running.
    private func makeSettings(label: String) -> (AppSettings, UserDefaults, TaskState) {
        let name = "app.hyperglide.tests.model-selection.\(label).\(UUID().uuidString)"
        suites.append(name)
        let defaults = InMemoryDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        XCTAssertTrue(settings.activateAI(model: "sonnet"))
        let task = TaskState()
        settings.isActivationBusy = { task.busy }
        let readiness = self.readiness!
        settings.modelReadinessCheck = { id, keys in try await readiness.check(id, keys) }
        let account = self.codexAccount!
        settings.modelReadinessServices = ModelReadinessServices(
            claudeStatus: { _ in ClaudeStatus() },
            codexAccount: { .chatGPT },
            codexAccountMark: { account.mark },
            listOpenCodeModels: { [] },
            openCodeSignIn: { account.openCode },
            listModels: { _, _ in [] })
        return (settings, defaults, task)
    }

    /// A key store of its own, in memory, for the addresses `settings` has.
    private func makeKeys(_ settings: AppSettings) -> APIKeyStore {
        APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] },
                    address: { [weak settings] in settings?.keyAddress(for: $0) })
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        try? await eventually(condition)
        XCTAssertTrue(condition(), file: file, line: line)
    }

    /// A few turns of the main queue: long enough for a late answer to arrive if it would.
    private func settle() async {
        for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(2)) }
    }

    private func assertUnchanged(_ settings: AppSettings, model: String = "sonnet",
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(settings.model, model, file: file, line: line)
        XCTAssertEqual(settings.aiActivationState, .activated, file: file, line: line)
        XCTAssertEqual(settings.barModelID, model, "the label stays the active model's", file: file, line: line)
        XCTAssertNil(settings.checkingModelID, file: file, line: line)
    }

    // MARK: - Success and refusal

    func testModelSelectionActivatesOnlyAfterAPositiveCheck() async {
        let (settings, defaults, _) = makeSettings(label: "success")
        let answers = Answers()

        settings.requestModelSelection(Self.target, keys: makeKeys(settings)) { answers.record($0) }

        // Waiting: "Checking…" for the target, nothing else changed, no answer yet.
        await waitUntil { self.readiness.calls == [Self.target] }
        XCTAssertEqual(settings.checkingModelID, Self.target)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.barModelID, "sonnet")
        XCTAssertTrue(answers.values.isEmpty)

        readiness.answer(0, nil)
        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, [nil])
        XCTAssertEqual(settings.model, Self.target)
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertNil(settings.checkingModelID)
        XCTAssertTrue(settings.savedProviders.contains("openai"))
        XCTAssertEqual(AppSettings(defaults: defaults).model, Self.target, "saved, also after a restart")

        await settle()
        XCTAssertEqual(answers.values.count, 1, "one answer only")
    }

    func testRefusedCheckAnswersItsProblemAndChangesNothing() async {
        let (settings, defaults, _) = makeSettings(label: "refused")
        let answers = Answers()

        settings.requestModelSelection(Self.target, keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        readiness.answer(0, "Not signed in")

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, ["Not signed in"])
        assertUnchanged(settings)
        XCTAssertFalse(settings.savedProviders.contains("openai"))
        XCTAssertEqual(AppSettings(defaults: defaults).model, "sonnet")
    }

    func testReselectingTheActiveModelIsCheckedAndChangesNothing() async {
        let (settings, _, _) = makeSettings(label: "same-model")
        let answers = Answers()

        settings.requestModelSelection("sonnet", keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls == ["sonnet"] }
        XCTAssertEqual(settings.checkingModelID, "sonnet")
        readiness.answer(0, nil)

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, [nil])
        assertUnchanged(settings)
    }

    func testAnEmptyModelIsRefusedWithoutACheck() async {
        let (settings, _, _) = makeSettings(label: "empty")
        let answers = Answers()

        settings.requestModelSelection("  ", keys: makeKeys(settings)) { answers.record($0) }

        XCTAssertEqual(answers.values, [L10n.tr("model.none_chosen")])
        XCTAssertTrue(readiness.calls.isEmpty)
        assertUnchanged(settings)
    }

    // MARK: - A task, a pause or a clip before and after the wait

    func testBusyBeforeTheWaitRefusesAtOnceWithoutACheck() async {
        let (settings, _, task) = makeSettings(label: "busy-before")
        let answers = Answers()
        task.busy = true

        settings.requestModelSelection(Self.target, keys: makeKeys(settings)) { answers.record($0) }

        // At once, before any wait, and the check never runs.
        XCTAssertEqual(answers.values, [L10n.tr("local_cmd.busy_task")])
        await settle()
        XCTAssertTrue(readiness.calls.isEmpty)
        assertUnchanged(settings)

        // Once the task, pause or clip ended, the same choice goes through.
        task.busy = false
        settings.requestModelSelection(Self.target, keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        readiness.answer(0, nil)
        await waitUntil { answers.values.count == 2 }
        XCTAssertEqual(answers.values.last, .some(nil))
        XCTAssertEqual(settings.model, Self.target)
    }

    func testATaskStartedDuringTheWaitWinsOverAPositiveCheck() async {
        let (settings, defaults, task) = makeSettings(label: "busy-during")
        let answers = Answers()

        settings.requestModelSelection(Self.target, keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        task.busy = true // A task, a pause or a clip analysis started meanwhile.
        readiness.answer(0, nil)

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, [L10n.tr("local_cmd.busy_task")])
        assertUnchanged(settings)
        XCTAssertEqual(AppSettings(defaults: defaults).model, "sonnet")
    }

    func testAConnectionInUseRefusesWithItsOwnMessage() async {
        let (settings, _, _) = makeSettings(label: "in-use")
        let answers = Answers()
        settings.isConnectionInUse = { $0 == AppSettings.claudeProviderID }

        settings.requestModelSelection(Self.target, keys: makeKeys(settings)) { answers.record($0) }

        XCTAssertEqual(answers.values, [L10n.tr("provider.key.in_use")])
        XCTAssertTrue(readiness.calls.isEmpty)
        assertUnchanged(settings)
    }

    // MARK: - Newer choices, cancelling, a check cancelled from inside

    func testANewerChoiceSupersedesTheOlderOneWhichNeverAnswersNorWrites() async {
        let (settings, _, _) = makeSettings(label: "newer")
        let older = Answers()
        let newer = Answers()
        let keys = makeKeys(settings)

        settings.requestModelSelection(Self.target, keys: keys) { older.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        settings.requestModelSelection("opus", keys: keys) { newer.record($0) }
        await waitUntil { self.readiness.calls.count == 2 }
        XCTAssertEqual(settings.checkingModelID, "opus")

        // The older check answers late, positively: no answer, no write, still checking the newer one.
        readiness.answer(0, nil)
        await settle()
        XCTAssertTrue(older.values.isEmpty)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.checkingModelID, "opus")

        readiness.answer(1, nil)
        await waitUntil { newer.values.count == 1 }
        XCTAssertEqual(newer.values, [nil])
        XCTAssertEqual(settings.model, "opus")
        XCTAssertNil(settings.checkingModelID)
        await settle()
        XCTAssertTrue(older.values.isEmpty)
    }

    func testANewerChoiceRefusedAtOnceStillEndsTheOlderOne() async {
        let (settings, _, task) = makeSettings(label: "newer-refused")
        let older = Answers()
        let newer = Answers()
        let keys = makeKeys(settings)

        settings.requestModelSelection(Self.target, keys: keys) { older.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        task.busy = true
        settings.requestModelSelection("opus", keys: keys) { newer.record($0) }
        XCTAssertEqual(newer.values, [L10n.tr("local_cmd.busy_task")])
        XCTAssertNil(settings.checkingModelID)

        task.busy = false
        readiness.answer(0, nil)
        await settle()
        XCTAssertTrue(older.values.isEmpty)
        assertUnchanged(settings)
    }

    func testCancelEndsTheChoiceWithoutAnswerOrChange() async {
        let (settings, _, _) = makeSettings(label: "cancel")
        let answers = Answers()

        settings.requestModelSelection(Self.target, keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        settings.cancelModelSelection()
        XCTAssertNil(settings.checkingModelID)

        readiness.answer(0, nil)
        await settle()
        XCTAssertTrue(answers.values.isEmpty)
        assertUnchanged(settings)

        // Nothing pending: cancelling again changes nothing.
        settings.cancelModelSelection()
        assertUnchanged(settings)
    }

    func testACheckCancelledFromInsideEndsUnconfirmed() async {
        let (settings, _, _) = makeSettings(label: "inner-cancel")
        let answers = Answers()

        settings.requestModelSelection(Self.target, keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        readiness.cancel(0)

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, [L10n.tr("codex.status.not_checked")])
        assertUnchanged(settings)
    }

    // MARK: - Changes made elsewhere during the wait

    /// A newer decision (Settings or setup) ends the check at once and quietly: its late answer changes nothing.
    func testAnotherModelActivatedDuringTheWaitIsNeverOverwritten() async {
        let (settings, _, _) = makeSettings(label: "changed-active")
        let answers = Answers()
        var cancelled = 0

        settings.requestModelSelection(Self.target, keys: makeKeys(settings), onCancel: { cancelled += 1 }) {
            answers.record($0)
        }
        await waitUntil { self.readiness.calls.count == 1 }
        XCTAssertTrue(settings.activateAI(model: "opus")) // Settings or setup, meanwhile.
        XCTAssertNil(settings.checkingModelID, "ended at once")
        XCTAssertEqual(cancelled, 1)
        readiness.answer(0, nil)

        await settle()
        XCTAssertTrue(answers.values.isEmpty, "no answer: nothing reopens, listens or speaks for the older choice")
        assertUnchanged(settings, model: "opus")
    }

    func testSkippingAIDuringTheWaitIsNeverTurnedIntoAnActivation() async {
        let (settings, _, _) = makeSettings(label: "changed-skip")
        let answers = Answers()

        settings.requestModelSelection(Self.target, keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        XCTAssertTrue(settings.skipAI())
        XCTAssertNil(settings.checkingModelID, "ended at once")
        readiness.answer(0, nil)

        await settle()
        XCTAssertTrue(answers.values.isEmpty)
        XCTAssertEqual(settings.aiActivationState, .skipped)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertNil(settings.checkingModelID)
    }

    func testTheTargetHiddenDuringTheWaitStaysHiddenAndInactive() async {
        let (settings, _, _) = makeSettings(label: "hidden")
        let answers = Answers()

        settings.requestModelSelection(Self.target, keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        XCTAssertTrue(settings.hideProvider("openai"))
        readiness.answer(0, nil)

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, [L10n.tr("provider.detail.changed_elsewhere")])
        XCTAssertTrue(settings.isProviderHidden("openai"))
        XCTAssertFalse(settings.savedProviders.contains("openai"))
        assertUnchanged(settings)
    }

    func testANewerEditOfTheTargetDuringTheWaitIsNotActivated() async {
        let (settings, _, _) = makeSettings(label: "target-edit")
        let answers = Answers()

        settings.requestModelSelection(Self.target, keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        settings.setImageMode(.never, for: .openai) // Saved for the target in Settings meanwhile.
        readiness.answer(0, nil)

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, [L10n.tr("provider.detail.changed_elsewhere")])
        XCTAssertEqual(settings.imageMode(for: .openai), .never, "the newer edit stays")
        assertUnchanged(settings)
    }

    func testAChangeBetweenTheClickAndTheStartAsksNothingOfTheChangedService() async {
        // Hidden, or another key, right after the click and before the choice starts: no check is sent at all.
        for change in ["hide", "key"] {
            let (settings, _, _) = makeSettings(label: "before-start-\(change)")
            let keys = makeKeys(settings)
            let answers = Answers()

            settings.requestModelSelection(Self.target, keys: keys) { answers.record($0) }
            XCTAssertEqual(settings.checkingModelID, Self.target)
            if change == "hide" {
                XCTAssertTrue(settings.hideProvider("openai"))
            } else {
                XCTAssertEqual(keys.save("sk-new", for: "openai", address: settings.keyAddress(for: .openai)), .done)
            }

            await waitUntil { answers.values.count == 1 }
            XCTAssertEqual(answers.values, [L10n.tr("provider.detail.changed_elsewhere")], change)
            XCTAssertTrue(readiness.calls.isEmpty, change)
            assertUnchanged(settings)
        }
    }

    func testTheSameModelWithAnotherKeyMeanwhileIsNoSuccess() async {
        // Already active at the click: a key changed during the wait is a change, not "already active".
        let (settings, _, _) = makeSettings(label: "same-id-other-key")
        let keys = makeKeys(settings)
        let address = settings.keyAddress(for: .openai)
        XCTAssertEqual(keys.save("sk-1", for: "openai", address: address), .done)
        XCTAssertTrue(settings.activateAI(model: Self.target))
        let answers = Answers()

        settings.requestModelSelection(Self.target, keys: keys) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        XCTAssertEqual(keys.save("sk-2", for: "openai", address: address), .done)
        readiness.answer(0, nil)

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, [L10n.tr("provider.detail.changed_elsewhere")])
        assertUnchanged(settings, model: Self.target)

        // Not active at the click, then activated elsewhere with another key during the wait: that newer decision
        // ends the check quietly, and its late answer says nothing.
        XCTAssertTrue(settings.activateAI(model: "sonnet"))
        settings.requestModelSelection(Self.target, keys: keys) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 2 }
        XCTAssertEqual(keys.save("sk-3", for: "openai", address: address), .done)
        XCTAssertTrue(settings.activateAI(model: Self.target))
        XCTAssertNil(settings.checkingModelID)
        readiness.answer(1, nil)

        await settle()
        XCTAssertEqual(answers.values.count, 1, "no answer for the ended check")
        XCTAssertEqual(settings.model, Self.target)
    }

    func testAnotherAccountOfTheActiveCodexWhileChoosingAnotherServiceIsAChange() async {
        let (settings, _, _) = makeSettings(label: "active-account")
        XCTAssertTrue(settings.activateAI(model: AppSettings.astraClipModelID))
        codexAccount.mark = CodexAccountMark(revision: 1, signedIn: true)
        let answers = Answers()

        settings.requestModelSelection("sonnet", keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        codexAccount.mark = CodexAccountMark(revision: 2, signedIn: true) // Another ChatGPT account meanwhile.
        readiness.answer(0, nil)

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, [L10n.tr("provider.detail.changed_elsewhere")])
        assertUnchanged(settings, model: AppSettings.astraClipModelID)
    }

    func testAFirstAccountConfirmationDuringTheWaitIsNoChange() async {
        // The first account read (0 to 1) and a sign-in on the same revision continue the account.
        for (before, after) in [(CodexAccountMark(revision: 0, signedIn: false), CodexAccountMark(revision: 1, signedIn: true)),
                                (CodexAccountMark(revision: 3, signedIn: false), CodexAccountMark(revision: 3, signedIn: true))] {
            let (settings, _, _) = makeSettings(label: "first-account-\(after.revision)")
            codexAccount.mark = before
            let answers = Answers()

            settings.requestModelSelection(AppSettings.astraClipModelID, keys: makeKeys(settings)) { answers.record($0) }
            await waitUntil { self.readiness.calls.count == 1 }
            codexAccount.mark = after
            readiness.answer(0, nil)

            await waitUntil { answers.values.count == 1 }
            XCTAssertEqual(answers.values, [nil])
            XCTAssertEqual(settings.model, AppSettings.astraClipModelID)
            readiness = DeferredReadiness()
        }
    }

    func testLeavingAnActiveOpenCodeWithAnUnreadableSignInStaysPossible() async {
        let (settings, _, _) = makeSettings(label: "leave-opencode")
        XCTAssertTrue(settings.activateAI(model: "opencode/big-pickle"))
        codexAccount.openCode = .unknown
        let answers = Answers()

        settings.requestModelSelection("sonnet", keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls == ["sonnet"] }
        readiness.answer(0, nil)

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, [nil])
        XCTAssertEqual(settings.model, "sonnet")
    }

    func testAnOpenCodeTargetWithAnUnreadableSignInIsNeverActivated() async {
        let (settings, _, _) = makeSettings(label: "target-opencode-unknown")
        codexAccount.openCode = .unknown
        let answers = Answers()

        settings.requestModelSelection("opencode/big-pickle", keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        readiness.answer(0, nil) // Even a check that says ready.

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, [L10n.tr("provider.opencode.account_unverified")])
        assertUnchanged(settings)
    }

    func testAFailedCheckThatSawASignOutAnswersItsProblemNotAChange() async {
        let (settings, _, _) = makeSettings(label: "failed-sign-out")
        let answers = Answers()

        settings.requestModelSelection(AppSettings.astraClipModelID, keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        codexAccount.mark = CodexAccountMark(revision: 1, signedIn: false)
        readiness.answer(0, "Signed out")

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, ["Signed out"], "the repair hint, not 'changed elsewhere'")
        assertUnchanged(settings)

        // The same sign-out under a positive answer is a change: never activated.
        codexAccount.mark = CodexAccountMark(revision: 1, signedIn: true)
        settings.requestModelSelection(AppSettings.astraClipModelID, keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 2 }
        codexAccount.mark = CodexAccountMark(revision: 1, signedIn: false)
        readiness.answer(1, nil)

        await waitUntil { answers.values.count == 2 }
        XCTAssertEqual(answers.values.last, .some(L10n.tr("provider.detail.changed_elsewhere")))
        assertUnchanged(settings)
    }

    func testTheGenerationTellsAnOwnChoiceFromANewerOne() async {
        let (settings, _, _) = makeSettings(label: "generation")
        let keys = makeKeys(settings)

        settings.requestModelSelection(Self.target, keys: keys) { _ in }
        let mine = settings.modelSelectionGeneration
        settings.requestModelSelection("opus", keys: keys) { _ in }
        XCTAssertNotEqual(settings.modelSelectionGeneration, mine, "a caller holding `mine` leaves the newer one alone")
        XCTAssertEqual(settings.checkingModelID, "opus")
        settings.cancelModelSelection()
    }

    // MARK: - Astra's clip consent, direct activation and skipping

    func testChoosingAstraNeverChangesTheClipConsent() async {
        let (settings, defaults, _) = makeSettings(label: "astra-consent")
        let answers = Answers()
        XCTAssertFalse(settings.astraClipConsent)

        settings.requestModelSelection(AppSettings.astraClipModelID, keys: makeKeys(settings)) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        readiness.answer(0, nil)

        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, [nil])
        XCTAssertEqual(settings.model, AppSettings.astraClipModelID)
        XCTAssertFalse(settings.astraClipConsent)
        XCTAssertFalse(AppSettings(defaults: defaults).astraClipConsent)
    }

    func testDirectActivationAndSkipAreRefusedWhileBusyAndKeepEverySetting() {
        let (settings, defaults, task) = makeSettings(label: "direct")
        settings.setImageMode(.never, for: .openai)
        task.busy = true

        XCTAssertEqual(settings.activationBusyProblem(), L10n.tr("local_cmd.busy_task"))
        XCTAssertFalse(settings.activateAI(model: Self.target))
        XCTAssertFalse(settings.activateAI())
        XCTAssertFalse(settings.skipAI())
        assertUnchanged(settings)
        XCTAssertFalse(settings.savedProviders.contains("openai"))
        XCTAssertEqual(settings.imageMode(for: .openai), .never)
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.model, "sonnet")
        XCTAssertEqual(reloaded.aiActivationState, .activated)

        // Saving an inactive connection is not an activation: it still works.
        XCTAssertTrue(settings.setBaseURL("http://192.168.1.50:11434", for: .ollama))
        settings.setRememberedModel("llama3", for: "ollama")
        XCTAssertEqual(settings.lastModel(for: .ollama), "llama3")
        XCTAssertEqual(settings.model, "sonnet")

        task.busy = false
        XCTAssertNil(settings.activationBusyProblem())
        XCTAssertTrue(settings.activateAI(model: Self.target))
        XCTAssertEqual(settings.model, Self.target)
        XCTAssertTrue(settings.skipAI())
        XCTAssertEqual(settings.aiActivationState, .skipped)
    }

    // MARK: - Choices started in Settings

    /// Model lists, tests, Codex's account and OpenCode's sign-in all answered by stand-ins.
    private func makeProviderState() -> UIProviderSetupState {
        UIProviderSetupState(
            testConnection: { _ in ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "stub") },
            listProviderModels: { _, _ in [] },
            codexAccount: { (revision: 1, signedIn: true) },
            openCodeSignIn: { .absent },
            notifications: NotificationCenter())
    }

    /// Settings, built but never shown: no window on screen, no CLI, no Keychain, no app-wide notices.
    private func makeController(_ settings: AppSettings, keys: APIKeyStore) -> SettingsWindowController {
        SettingsWindowController(settings: settings, claudeStatus: { ClaudeStatus() }, permissions: GrantedPermissions(),
                                 keys: keys, codexStatusProvider: { nil },
                                 makeProviderState: { self.makeProviderState() }, autosavesFrame: false)
    }

    func testSettingsCancelTheirOwnChoiceOnDetailsSectionOrCloseAndALateAnswerActivatesNothing() async {
        for action in ["details", "section", "close"] {
            readiness = DeferredReadiness()
            let (settings, _, _) = makeSettings(label: "settings-own-\(action)")
            let controller = makeController(settings, keys: makeKeys(settings))
            let center = controller.aiCenterForTesting
            controller.selectSection(.ai)
            let answers = Answers()

            center.requestModelSelection(Self.target) { answers.record($0) }
            await waitUntil { self.readiness.calls.count == 1 }
            XCTAssertEqual(settings.checkingModelID, Self.target, action)
            XCTAssertEqual(center.ownedModelSelectionGeneration, settings.modelSelectionGeneration, action)

            switch action {
            case "details":
                controller.navigateToAI(.provider("ollama"))
                XCTAssertEqual(controller.inspectedAIProviderID, "ollama")
            case "section":
                controller.selectSection(.behavior)
                XCTAssertEqual(controller.selectedSection, .behavior)
            default:
                let closed = Answers()
                XCTAssertTrue(center.requestWindowClose { closed.record(nil) })
                XCTAssertEqual(closed.values.count, 1)
            }
            XCTAssertNil(settings.checkingModelID, action)
            XCTAssertNil(center.ownedModelSelectionGeneration, action)

            // The check answers late, positively: no answer, nothing activated.
            readiness.answer(0, nil)
            await settle()
            XCTAssertTrue(answers.values.isEmpty, action)
            assertUnchanged(settings)
        }
    }

    func testSettingsLeaveANewerChoiceFromABarAloneAlsoForTheSameModel() async {
        for barModel in [Self.target, "opus"] {
            readiness = DeferredReadiness()
            let (settings, _, _) = makeSettings(label: "settings-bar-\(barModel.count)")
            let keys = makeKeys(settings)
            let controller = makeController(settings, keys: keys)
            let center = controller.aiCenterForTesting
            controller.selectSection(.ai)
            let fromSettings = Answers()
            let fromBar = Answers()

            center.requestModelSelection(Self.target) { fromSettings.record($0) }
            await waitUntil { self.readiness.calls.count == 1 }
            settings.requestModelSelection(barModel, keys: keys) { fromBar.record($0) }
            await waitUntil { self.readiness.calls.count == 2 }

            // Details, another section and closing all leave the bar's choice running.
            controller.navigateToAI(.provider("ollama"))
            controller.selectSection(.behavior)
            XCTAssertTrue(center.requestWindowClose {})
            XCTAssertEqual(settings.checkingModelID, barModel)

            readiness.answer(0, nil) // Settings' own, superseded: never answers nor writes.
            await settle()
            XCTAssertTrue(fromSettings.values.isEmpty)
            XCTAssertEqual(settings.model, "sonnet")
            XCTAssertEqual(settings.checkingModelID, barModel)

            readiness.answer(1, nil)
            await waitUntil { fromBar.values.count == 1 }
            XCTAssertEqual(fromBar.values, [nil])
            XCTAssertEqual(settings.model, barModel)
            XCTAssertTrue(fromSettings.values.isEmpty)
        }
    }

    func testAstraFromSettingsKeepsTheConsentAndARefusalLeadsToCodex() async {
        let (settings, _, _) = makeSettings(label: "settings-astra")
        let controller = makeController(settings, keys: makeKeys(settings))
        let center = controller.aiCenterForTesting
        XCTAssertFalse(settings.astraClipConsent)
        controller.selectSection(.astraClips)
        let answers = Answers()

        // Refused: the model, the label and the consent stay.
        center.requestModelSelection(AppSettings.astraClipModelID) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 1 }
        readiness.answer(0, "Not signed in")
        await waitUntil { answers.values.count == 1 }
        XCTAssertEqual(answers.values, ["Not signed in"])
        assertUnchanged(settings)
        XCTAssertFalse(settings.astraClipConsent)
        XCTAssertNil(center.ownedModelSelectionGeneration)

        // "Open Codex" after the refusal, as the Astra section does it: the Codex card, not the active service.
        controller.selectSection(.ai)
        center.requestNavigation(to: .provider(ModelChoice.codexPresetID))
        XCTAssertEqual(controller.selectedSection, .ai)
        XCTAssertEqual(controller.inspectedAIProviderID, ModelChoice.codexPresetID)
        XCTAssertEqual(settings.providerID, AppSettings.claudeProviderID)
        assertUnchanged(settings)
        XCTAssertFalse(settings.astraClipConsent)

        // Accepted with the consent given earlier: Astra is active and the consent is still the user's own.
        settings.astraClipConsent = true
        controller.selectSection(.astraClips)
        center.requestModelSelection(AppSettings.astraClipModelID) { answers.record($0) }
        await waitUntil { self.readiness.calls.count == 2 }
        readiness.answer(1, nil)
        await waitUntil { answers.values.count == 2 }
        XCTAssertEqual(answers.values.last, .some(nil))
        XCTAssertEqual(settings.model, AppSettings.astraClipModelID)
        XCTAssertTrue(settings.astraClipConsent)
    }
}

// MARK: - Test doubles

/// Whether a task, a pause or a clip runs, as the app delegate will report it.
@MainActor
private final class TaskState {
    var busy = false
}

private final class GrantedPermissions: PermissionsProviding {
    func state(_ kind: PermissionKind) -> PermissionState { .granted }
    func request(_ kind: PermissionKind) async -> PermissionState { .granted }
    func openSystemSettings(_ kind: PermissionKind) {}
}

@MainActor
private final class AccountBox {
    var mark = CodexAccountMark(revision: 1, signedIn: true)
    var openCode = OpenCodeSignInMark.absent
}

@MainActor
private final class Answers {
    private(set) var values: [String?] = []
    func record(_ value: String?) { values.append(value) }
}

/// A readiness check that waits until the test answers it, in any order.
@MainActor
private final class DeferredReadiness {
    private(set) var calls: [String] = []
    private var pending: [CheckedContinuation<String?, Error>?] = []

    func check(_ id: String, _ keys: APIKeyStore) async throws -> String? {
        calls.append(id)
        return try await withCheckedThrowingContinuation { continuation in
            pending.append(continuation)
        }
    }

    func answer(_ index: Int, _ value: String?) {
        guard index < pending.count, let continuation = pending[index] else { return XCTFail("no check \(index)") }
        pending[index] = nil
        continuation.resume(returning: value)
    }

    func cancel(_ index: Int) {
        guard index < pending.count, let continuation = pending[index] else { return XCTFail("no check \(index)") }
        pending[index] = nil
        continuation.resume(throwing: CancellationError())
    }

    func resumeAll() {
        for index in pending.indices {
            pending[index]?.resume(returning: nil)
            pending[index] = nil
        }
    }
}
