import AppKit
import Combine
import Foundation
import GlideTestSupport
import os
import SwiftUI
import XCTest
@testable import GlideCore
@testable import Glide

@MainActor
final class AIActivationMigrationTests: XCTestCase {
    private var suites: [String] = []
    private var previousUsesKeychain = true
    private var previousSharedLocalization = (selection: InterfaceLanguage.system, language: ResolvedInterfaceLanguage.english)
    private var previousL10nLocalization = (selection: InterfaceLanguage.system, language: ResolvedInterfaceLanguage.english)

    override func setUp() async throws {
        previousUsesKeychain = APIKeyStore.shared.usesKeychain
        previousSharedLocalization = (AppLocalization.shared.selection, AppLocalization.shared.language)
        previousL10nLocalization = (L10n.currentSelection, L10n.currentLanguage)
        APIKeyStore.shared.usesKeychain = false
    }

    override func tearDown() async throws {
        for suite in suites {
            InMemoryDefaults().removePersistentDomain(forName: suite)
        }
        suites = []
        AppLocalization.shared.setSelection(
            previousSharedLocalization.selection,
            preferredLanguages: [previousSharedLocalization.language.rawValue]
        )
        L10n.setSelection(
            previousL10nLocalization.selection,
            preferredLanguages: [previousL10nLocalization.language.rawValue]
        )
        APIKeyStore.shared.usesKeychain = previousUsesKeychain
    }

    private func makeDefaults(label: String = "ai-activation") -> (name: String, defaults: UserDefaults) {
        let name = "app.hyperglide.tests.\(label).\(UUID().uuidString)"
        suites.append(name)
        let defaults = InMemoryDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (name, defaults)
    }

    /// Answers at once without any server; `listCalls` counts the model lists asked for.
    private func makeStubProviderState(listCalls: OSAllocatedUnfairLock<Int>? = nil) -> UIProviderSetupState {
        UIProviderSetupState(
            testConnection: { _ in ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "stub") },
            listProviderModels: { _, _ in
                listCalls?.withLock { $0 += 1 }
                return ["llama3", "qwen3.5"]
            },
            // Setup lists every service: never look at a real OpenCode sign-in file.
            openCodeSignIn: { .absent }
        )
    }

    // MARK: - 0.5.1 Migration & Restart Persistence

    func testOneTimeMigrationDistinguishesAllFiveProfilesWithoutConfirmingSession() {
        // 1. Clean profile: default "sonnet" does NOT activate AI.
        let (_, cleanDefaults) = makeDefaults(label: "clean")
        XCTAssertEqual(AppSettings.migrateAIActivationIfNeeded(defaults: cleanDefaults), .unconfigured)
        let clean = AppSettings(defaults: cleanDefaults)
        XCTAssertEqual(clean.aiActivationState, .unconfigured)
        XCTAssertFalse(clean.isAIActivated)
        XCTAssertFalse(clean.isAISkipped)
        XCTAssertFalse(clean.usesClaudeCode)
        XCTAssertTrue(clean.needsSetup(missingRequiredPermissions: false))
        XCTAssertFalse(clean.agentSettings.aiActivated)

        // 2. Interrupted onboarding (0.5.1 closed before completion, no stored model).
        let (_, interruptedDefaults) = makeDefaults(label: "interrupted")
        interruptedDefaults.set(false, forKey: "hasCompletedOnboarding")
        XCTAssertEqual(AppSettings.migrateAIActivationIfNeeded(defaults: interruptedDefaults), .unconfigured)
        let interrupted = AppSettings(defaults: interruptedDefaults)
        XCTAssertEqual(interrupted.aiActivationState, .unconfigured)
        XCTAssertFalse(interrupted.isAIActivated)
        XCTAssertTrue(interrupted.needsSetup(missingRequiredPermissions: false))

        // 3. Explicit skip takes precedence even if model and onboarding completion exist.
        let (_, skippedDefaults) = makeDefaults(label: "skipped")
        skippedDefaults.set("sonnet", forKey: "model")
        skippedDefaults.set(true, forKey: "hasCompletedOnboarding")
        skippedDefaults.set(AIActivationState.skipped.rawValue, forKey: "aiActivationState")
        XCTAssertEqual(AppSettings.migrateAIActivationIfNeeded(defaults: skippedDefaults), .skipped)
        let skipped = AppSettings(defaults: skippedDefaults)
        XCTAssertEqual(skipped.aiActivationState, .skipped)
        XCTAssertFalse(skipped.isAIActivated)
        XCTAssertTrue(skipped.isAISkipped)
        XCTAssertFalse(skipped.usesClaudeCode)
        XCTAssertFalse(skipped.needsSetup(missingRequiredPermissions: false))

        // 4. Completed 0.5.1 onboarding without stored "model" key preserves default Sonnet as activated choice.
        let (_, completedNoModelDefaults) = makeDefaults(label: "completed-no-model")
        completedNoModelDefaults.set(true, forKey: "hasCompletedOnboarding")
        XCTAssertEqual(AppSettings.migrateAIActivationIfNeeded(defaults: completedNoModelDefaults), .activated)
        let completedNoModel = AppSettings(defaults: completedNoModelDefaults)
        XCTAssertEqual(completedNoModel.aiActivationState, .activated)
        XCTAssertTrue(completedNoModel.isAIActivated)
        XCTAssertEqual(completedNoModel.model, "sonnet")
        XCTAssertTrue(completedNoModel.usesClaudeCode)

        // 5. Saved 0.5.1 model preserves exact selection (also without confirming session on its own).
        let (_, savedModelDefaults) = makeDefaults(label: "saved-model")
        savedModelDefaults.set("codex/gpt-6.3-astra", forKey: "model")
        savedModelDefaults.set(true, forKey: "hasCompletedOnboarding")
        XCTAssertEqual(AppSettings.migrateAIActivationIfNeeded(defaults: savedModelDefaults), .activated)
        let savedModel = AppSettings(defaults: savedModelDefaults)
        XCTAssertEqual(savedModel.aiActivationState, .activated)
        XCTAssertEqual(savedModel.model, "codex/gpt-6.3-astra")
        XCTAssertFalse(CodexAccountDisplay.notChecked.isReady, "A migrated selection must not confirm Codex session")
    }

    func testSkipAndRevokedPermissionsSurviveRestartWithoutReMigrationOrReset() {
        let (_, defaults) = makeDefaults(label: "restart-no-reset")
        defaults.set(true, forKey: "hasCompletedOnboarding")
        defaults.set("sonnet", forKey: "model")

        // First 0.6.0 migration activates existing 0.5.1 choice.
        XCTAssertEqual(AppSettings.migrateAIActivationIfNeeded(defaults: defaults), .activated)

        // User explicitly skips AI later.
        let settings = AppSettings(defaults: defaults)
        settings.skipAI()
        XCTAssertEqual(settings.aiActivationState, .skipped)

        // Restart: migration runs again as a no-op and never resets `.skipped` back to `.activated`.
        XCTAssertEqual(AppSettings.migrateAIActivationIfNeeded(defaults: defaults), .skipped)
        let restarted = AppSettings(defaults: defaults)
        XCTAssertEqual(restarted.aiActivationState, .skipped)
        XCTAssertFalse(restarted.isAIActivated)
        XCTAssertTrue(restarted.isAISkipped)
        XCTAssertFalse(restarted.needsSetup(missingRequiredPermissions: false))

        // Revoked macOS permissions reopen onboarding for permissions only without resetting skip/AI state.
        XCTAssertTrue(restarted.needsSetup(missingRequiredPermissions: true))
        XCTAssertTrue(restarted.onboardingReturnsForPermissionsOnly(missingRequiredPermissions: true))
        XCTAssertEqual(restarted.aiActivationState, .skipped)
    }

    func testLegacyDataMigrationPlusActivationMigrationPreservesOldChoice() {
        let oldDomain = makeDefaults(label: "old-051")
        let newDomain = makeDefaults(label: "new-060")
        oldDomain.defaults.set(true, forKey: "hasCompletedOnboarding")
        oldDomain.defaults.set("haiku", forKey: "model")

        LegacyDataMigration.runIfNeeded(
            context: LegacyDataMigration.Context(
                bundleIdentifier: "app.hyperglide.mac",
                defaults: newDomain.defaults,
                newDefaultsDomain: newDomain.name,
                sources: [
                    RenameMigration.Source(
                        defaultsDomain: oldDomain.name,
                        keychainService: "app.glide.mac",
                        supportFolder: "Glide",
                        cachesFolder: "Glide"
                    ),
                ],
                targetKeychainService: "app.hyperglide.mac",
                supportDirectory: nil,
                cachesDirectory: nil,
                keychain: InertKeychainMigrator()
            ),
            touchKeychain: false
        )

        XCTAssertEqual(AppSettings.migrateAIActivationIfNeeded(defaults: newDomain.defaults), .activated)
        let migrated = AppSettings(defaults: newDomain.defaults)
        XCTAssertEqual(migrated.model, "haiku")
        XCTAssertTrue(migrated.isAIActivated)
    }

    // MARK: - Both Command Bars & Draft Preservation

    func testBothCommandBarsShowChooseAIWithoutEffortAndShowActionInConversation() {
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] })
        keys.usesKeychain = false

        for hybrid in [false, true] {
            for (lang, expectedLabel) in [(InterfaceLanguage.polish, "Wybierz AI"), (.english, "Choose AI")] {
                let (_, defaults) = makeDefaults(label: "bar-\(hybrid)-\(lang.rawValue)")
                let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
                settings.interfaceLanguage = lang
                settings.hybridBar = hybrid
                settings.skipAI()

                let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys)
                let delegate = SpyPanelDelegate(settings: settings)
                panel.delegate = delegate
                panel.setSetupHint(L10n.tr("app.hint.choose_ai"), actionTitle: L10n.tr("bar.hint.choose_ai")) {
                    delegate.panelRequestedAISetup()
                }
                defer { panel.hide() }

                XCTAssertEqual(panel.model.modelID, AppSettings.unselectedModelID)
                XCTAssertEqual(CommandBarComposer.modelLabel(for: panel.model.modelID), expectedLabel)
                XCTAssertEqual(panel.model.effortOptions, [], "Inactive AI must not expose reasoning levels")
                XCTAssertEqual(panel.model.effort, "")
                XCTAssertEqual(panel.model.setupHintActionTitle, expectedLabel)

                // Open the bar for typing: both bars show Choose AI without effort and keep the setup hint visible.
                panel.focusInput()
                XCTAssertTrue(panel.isVisible)
                XCTAssertEqual(panel.model.surface, .typing)
                XCTAssertTrue(panel.model.showsComposerToolbar)
                XCTAssertTrue(panel.model.sheetIsVisible)
                XCTAssertFalse(panel.model.usesHybridCard)
                XCTAssertEqual(panel.model.setupHintActionTitle, expectedLabel)

                // Also in conversation (e.g. after running a local command while visible), both bars keep the action visible.
                panel.showLocalFeedback("Zapisano notatkę.", error: false)
                XCTAssertEqual(panel.model.surface, .conversation)
                XCTAssertTrue(panel.model.sheetIsVisible)
                XCTAssertEqual(panel.model.usesHybridCard, hybrid)
                XCTAssertEqual(panel.model.showsHistory, !hybrid)
                XCTAssertEqual(panel.model.latestReply?.text, "Zapisano notatkę.")
                XCTAssertTrue(panel.model.showsComposerToolbar)
                XCTAssertEqual(panel.model.setupHintActionTitle, expectedLabel)

                // Resigning key focus and receiving another local result moves through finished back to conversation.
                panel.resignKeyFocus()
                panel.showLocalFeedback("Dodano wpis.", error: false)
                XCTAssertEqual(panel.model.surface, .finished)
                XCTAssertTrue(panel.model.sheetIsVisible)
                XCTAssertEqual(panel.model.usesHybridCard, hybrid)
                panel.focusInput()
                XCTAssertEqual(panel.model.surface, .conversation)
                XCTAssertTrue(panel.model.sheetIsVisible)
                XCTAssertEqual(panel.model.usesHybridCard, hybrid)
                XCTAssertEqual(panel.model.setupHintActionTitle, expectedLabel)

                panel.model.onSetupHintAction?()
                XCTAssertEqual(delegate.aiSetupRequests, 1)
                panel.model.onOpenAISetup()
                XCTAssertEqual(delegate.aiSetupRequests, 2)

                // Selecting a model activates AI and restores effort options without restart.
                panel.model.onSelectModel("sonnet")
                XCTAssertTrue(settings.isAIActivated)
                XCTAssertEqual(panel.model.modelID, "sonnet")
                XCTAssertEqual(panel.model.effortOptions, ["low", "medium", "high"])
            }
        }
    }

    func testPreserveDraftIfEmptyKeepsTextAndTranscriptWithoutOverwritingNewerDraft() {
        let (_, defaults) = makeDefaults(label: "draft-preserve")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.skipAI()

        let panel = CommandPanelController(settings: settings, offscreen: true)
        let delegate = SpyPanelDelegate(settings: settings)
        panel.delegate = delegate
        panel.show()
        defer { panel.hide() }

        // Blocked submit restores draft when field is empty.
        panel.focusInput()
        panel.debugSetInput("Przygotuj podsumowanie")
        panel.model.onReturn()
        XCTAssertEqual(delegate.submitted, ["Przygotuj podsumowanie"])
        panel.preserveDraftIfEmpty("Przygotuj podsumowanie")
        XCTAssertEqual(panel.model.input, "Przygotuj podsumowanie")

        // If user already started typing a newer draft, preserveDraftIfEmpty must NOT overwrite it.
        panel.debugSetInput("Nowszy szkic użytkownika")
        panel.preserveDraftIfEmpty("Stary transkrypt głosowy")
        XCTAssertEqual(panel.model.input, "Nowszy szkic użytkownika")

        // Blocked retry forwards instruction without auto-sending or losing it.
        panel.debugSetInput("")
        panel.agentTaskStarted("Ponów to zadanie")
        panel.agentPhaseChanged(.acting)
        panel.agentError("Brak połączenia")
        panel.agentPhaseChanged(.error("Brak połączenia"))
        panel.model.onRetry()
        XCTAssertEqual(delegate.submitted.last, "Ponów to zadanie")
        panel.preserveDraftIfEmpty("Ponów to zadanie")
        XCTAssertEqual(panel.model.input, "Ponów to zadanie")
    }

    // MARK: - Local Commands When AI Is Skipped

    func testLocalCommandsRunWhenAISkippedAndEffortChangeIsRefused() async {
        let (_, defaults) = makeDefaults(label: "local-skipped")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.skipAI()

        var events: [String] = []
        var feedbacks: [(String, Bool)] = []
        let perf = PerfTrace(file: FileManager.default.temporaryDirectory.appendingPathComponent("perf-\(UUID().uuidString).jsonl"),
                             isEnabled: { false })
        let router = LocalCommandRouter(
            settings: settings,
            confirm: { _ in true },
            hideBar: { events.append("hideBar") },
            openSettings: { events.append("settings") },
            clearDrawings: { events.append("clearDrawings") },
            newConversation: { events.append("newConversation") },
            setRecording: { _ in },
            setConversation: { _ in },
            feedback: { text, isError in feedbacks.append((text, isError)) },
            actions: LocalCommandActions(
                openT3: { _, _ in "Otwarto T3 Code." },
                screenStudio: { _, _ in "ok" },
                note: { _, _ in "zapisano" }
            ),
            perf: perf,
            keys: APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] })
        )

        XCTAssertTrue(router.handle("Pokaż półkę", agentBusy: false))
        await router.currentTask?.value
        XCTAssertTrue(router.handle("Otwórz ustawienia Hyperglide", agentBusy: false))
        XCTAssertTrue(router.handle("Ukryj pasek", agentBusy: false))
        XCTAssertEqual(events, ["settings", "hideBar"])

        // Effort change must be refused cleanly while AI is skipped.
        XCTAssertTrue(router.handle("Ustaw effort na wysoki", agentBusy: false))
        XCTAssertEqual(feedbacks.last?.1, true)
        XCTAssertFalse(settings.isAIActivated)
        XCTAssertTrue(settings.isAISkipped)
    }

    // MARK: - Onboarding Skip & Codex Readiness Separation

    func testOnboardingSkipAndCodexReadinessAreSeparatedInPLAndEN() async throws {
        let keys = APIKeyStore()
        keys.usesKeychain = false

        for lang in [InterfaceLanguage.polish, .english] {
            let (_, defaults) = makeDefaults(label: "onboarding-\(lang.rawValue)")
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            let perms = MockOnboardingPermissions()

            let codexStatus = TestBox<CodexAccountStatus?>(nil)
            let claudeStatusCalls = TestBox(0)
            let controller = OnboardingWindowController(
                settings: settings,
                claudeStatus: {
                    claudeStatusCalls.value += 1
                    return ClaudeStatus()
                },
                permissions: perms,
                hotKeyName: "⌥Space",
                keys: keys,
                codexStatusProvider: { codexStatus.value },
                makeProviderState: { self.makeStubProviderState() }
            )

            let window = controller.windowForTesting
            let flow = controller.flowForTesting
            controller.pagerForTesting.skip()
            XCTAssertEqual(window.frame.width, 560, accuracy: 1)

            // Clean profile does not run Claude status check in background on prepare/appear.
            flow.onAppear()
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(claudeStatusCalls.value, 0)

            window.contentView?.layoutSubtreeIfNeeded()
            AccessibleTexts.enable(true)
            defer {
                AccessibleTexts.enable(false)
                window.close()
            }
            window.contentView?.layoutSubtreeIfNeeded()
            _ = AccessibleTexts.all(in: window)
            try await Task.sleep(for: .milliseconds(30))
            let texts = AccessibleTexts.all(in: window)
            let expectedSkipTitle = L10n.tr("onboarding.ai.skip", language: lang.resolved())
            XCTAssertTrue(texts.contains(expectedSkipTitle), "Expected skip button '\(expectedSkipTitle)' in \(texts)")
            XCTAssertTrue(texts.contains { $0.contains(L10n.tr("onboarding.ai.choose_placeholder", language: lang.resolved())) })

            // Codex without confirmed ChatGPT session is never ready even though apiSetupProblem == nil.
            flow.selectProvider("codex")
            XCTAssertNil(controller.draftSettingsForTesting.apiSetupProblem(keys: keys))
            XCTAssertFalse(CodexAccountDisplay.notChecked.isReady)
            XCTAssertFalse(CodexAccountDisplay.status(.signedOut).isReady)
            XCTAssertTrue(CodexAccountDisplay.status(.chatGPT).isReady)
            XCTAssertFalse(flow.aiReady)
            XCTAssertEqual(flow.aiState, .denied)

            codexStatus.value = .chatGPT
            flow.refreshCodexStatus()
            XCTAssertTrue(flow.aiReady)
            XCTAssertEqual(flow.aiState, .granted)

            // Explicit skip separates skip state from AI readiness and survives window close.
            flow.skipAI()
            XCTAssertTrue(settings.isAISkipped)
            XCTAssertFalse(settings.isAIActivated)
            XCTAssertEqual(flow.selectedProviderTag, "")
            XCTAssertEqual(flow.aiState, .notDetermined)
        }
    }

    // MARK: - Audit Cases: No Momentary Activation, Navigation Isolation & Permissions Parity

    func testAssigningModelOrSelectingProviderAfterSkipNeverActivatesAI() {
        let (_, defaults) = makeDefaults(label: "skip-no-auto-activate")
        let keys = APIKeyStore()
        keys.usesKeychain = false
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.skipAI()

        var observedStates: [AIActivationState] = []
        let cancellable = settings.$aiActivationState.sink { observedStates.append($0) }
        defer { cancellable.cancel() }

        settings.model = "codex/gpt-6.3-astra"
        settings.selectProvider("openai")
        settings.model = "ollama/qwen3.5"

        XCTAssertFalse(observedStates.contains(.activated), "Assigning model after skip must never activate AI, even momentarily")
        XCTAssertEqual(settings.aiActivationState, .skipped)
        XCTAssertFalse(settings.isAIActivated)
        XCTAssertTrue(settings.isAISkipped)
        XCTAssertNil(settings.selectedAPIConfig(keys: keys))

        let restarted = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        XCTAssertEqual(restarted.aiActivationState, .skipped)
        XCTAssertFalse(restarted.isAIActivated)
    }

    func testOnboardingSkipBrowseUnreadyCodexCancelAndRestartPreservesSkipAndModel() {
        let (_, defaults) = makeDefaults(label: "browse-codex-cancel")
        let keys = APIKeyStore()
        keys.usesKeychain = false
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.skipAI()
        XCTAssertEqual(settings.model, "sonnet")

        var observedStates: [AIActivationState] = []
        var observedModels: [String] = []
        let c1 = settings.$aiActivationState.dropFirst().sink { observedStates.append($0) }
        let c2 = settings.$model.dropFirst().sink { observedModels.append($0) }
        defer { c1.cancel(); c2.cancel() }

        let perms = MockOnboardingPermissions()
        let controller = OnboardingWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus() },
            permissions: perms,
            hotKeyName: "⌥Space",
            keys: keys,
            codexStatusProvider: { .signedOut },
            makeProviderState: { self.makeStubProviderState() }
        )

        let draftSettings = controller.draftSettingsForTesting
        let flow = controller.flowForTesting
        let window = controller.windowForTesting
        flow.onAppear()

        // Simulate browsing unready Codex in onboarding, then cancelling (closing without confirmation).
        flow.selectProvider("codex")
        XCTAssertEqual(draftSettings.model, "codex/gpt-6.3-astra")
        XCTAssertFalse(flow.aiReady)
        window.close()

        XCTAssertTrue(observedStates.isEmpty, "Browsing another provider must not change or momentarily activate AI")
        XCTAssertTrue(observedModels.isEmpty, "Browsing another provider must not mutate the active model")
        XCTAssertEqual(settings.aiActivationState, .skipped)
        XCTAssertEqual(settings.model, "sonnet")

        let restarted = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(restarted.aiActivationState, .skipped)
        XCTAssertEqual(restarted.model, "sonnet")
        XCTAssertFalse(restarted.isAIActivated)
    }

    func testExplicitReturnFromSkipToDefaultSonnetWorksThroughBarAndVoiceAndExplicitAction() async {
        // 1. Command bar menu pick back to default "sonnet"
        let (_, d1) = makeDefaults(label: "return-sonnet-bar")
        let s1 = AppSettings(defaults: d1, preferredLanguages: ["pl-PL"])
        s1.skipAI()
        XCTAssertEqual(s1.model, "sonnet")

        let panel = CommandPanelController(settings: s1, offscreen: true)
        let delegate = SpyPanelDelegate(settings: s1)
        panel.delegate = delegate
        defer { panel.hide() }
        XCTAssertEqual(panel.model.modelID, AppSettings.unselectedModelID)
        panel.model.onSelectModel("sonnet")
        XCTAssertTrue(s1.isAIActivated)
        XCTAssertEqual(s1.model, "sonnet")
        XCTAssertEqual(panel.model.modelID, "sonnet")
        XCTAssertEqual(panel.model.effortOptions, ["low", "medium", "high"])

        // 2. Voice command ("Wróć do Sonneta") back to default "sonnet"
        let (_, d2) = makeDefaults(label: "return-sonnet-voice")
        let s2 = AppSettings(defaults: d2, preferredLanguages: ["pl-PL"])
        s2.skipAI()
        var feedbacks: [(String, Bool)] = []
        let perf = PerfTrace(file: FileManager.default.temporaryDirectory.appendingPathComponent("perf-\(UUID().uuidString).jsonl"),
                             isEnabled: { false })
        // The one activation rule's check, never the real Claude Code: not ready first, then ready.
        let readiness = TestBox<String?>("Claude Code: brak sesji")
        let checked = TestBox<[String]>([])
        s2.modelReadinessCheck = { id, _ in
            checked.value.append(id)
            return readiness.value
        }
        let setupTargets = TestBox<[SettingsAITarget]>([])
        let setupProblems = TestBox<[String]>([])
        let router = LocalCommandRouter(
            settings: s2,
            confirm: { _ in true },
            hideBar: {},
            openSettings: {},
            clearDrawings: {},
            setRecording: { _ in },
            setConversation: { _ in },
            feedback: { text, isError in feedbacks.append((text, isError)) },
            actions: LocalCommandActions(openT3: { _, _ in "" }, screenStudio: { _, _ in "" }, note: { _, _ in "" }),
            perf: perf,
            keys: APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] }),
            openAISetup: { target, problem in
                setupTargets.value.append(target)
                setupProblems.value.append(problem)
            }
        )
        // Not ready: said, leads to Claude Code's settings, AI stays skipped (also after a restart).
        XCTAssertTrue(router.handle("Wróć do Sonneta", agentBusy: false))
        await router.currentTask?.value
        XCTAssertFalse(router.isBusy)
        XCTAssertEqual(checked.value, ["sonnet"])
        XCTAssertEqual(feedbacks.last?.0, "Claude Code: brak sesji")
        XCTAssertEqual(feedbacks.last?.1, true)
        XCTAssertEqual(setupTargets.value, [.provider(AppSettings.claudeProviderID)])
        XCTAssertEqual(setupProblems.value, ["Claude Code: brak sesji"])
        XCTAssertTrue(s2.isAISkipped)
        XCTAssertFalse(s2.isAIActivated)
        XCTAssertTrue(AppSettings(defaults: d2, preferredLanguages: ["pl-PL"]).isAISkipped)
        // Ready: activated, then said, and kept after a restart.
        readiness.value = nil
        XCTAssertTrue(router.handle("Wróć do Sonneta", agentBusy: false))
        await router.currentTask?.value
        XCTAssertEqual(checked.value, ["sonnet", "sonnet"])
        XCTAssertTrue(s2.isAIActivated)
        XCTAssertEqual(s2.model, "sonnet")
        XCTAssertEqual(feedbacks.last?.0, L10n.format("local_cmd.model_selected", ModelChoice.displayName(for: "sonnet")))
        XCTAssertEqual(feedbacks.last?.1, false)
        let restarted = AppSettings(defaults: d2, preferredLanguages: ["pl-PL"])
        XCTAssertTrue(restarted.isAIActivated)
        XCTAssertEqual(restarted.model, "sonnet")

        // 3. Explicit Settings action (`activateAI(model:)`) back to default "sonnet"
        let (_, d3) = makeDefaults(label: "return-sonnet-settings")
        let s3 = AppSettings(defaults: d3, preferredLanguages: ["pl-PL"])
        s3.skipAI()
        s3.activateAI(model: s3.model)
        XCTAssertTrue(s3.isAIActivated)
        XCTAssertEqual(s3.model, "sonnet")
    }

    func testOnboardingContinueAnywayAndStartRequirePermissionsWhenSkipped() async {
        let (_, defaults) = makeDefaults(label: "onboarding-permissions-gate")
        let keys = APIKeyStore()
        keys.usesKeychain = false
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.interfaceLanguage = .english
        let perms = MockOnboardingPermissions()
        perms.states[.screenRecording] = .denied
        perms.states[.accessibility] = .granted

        let finishedCount = TestBox(0)
        let controller = OnboardingWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus() },
            permissions: perms,
            hotKeyName: "⌥Space",
            keys: keys,
            codexStatusProvider: { nil },
            makeProviderState: { self.makeStubProviderState() }
        )
        controller.onFinish = { finishedCount.value += 1 }
        controller.pagerForTesting.skip()
        let window = controller.windowForTesting
        let flow = controller.flowForTesting
        flow.onAppear()
        window.contentView?.layoutSubtreeIfNeeded()

        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            window.close()
        }
        _ = AccessibleTexts.all(in: window)
        try? await Task.sleep(for: .milliseconds(30))
        let texts = AccessibleTexts.all(in: window)
        XCTAssertTrue(texts.contains("Continue anyway"), "Expected Continue anyway button in \(texts)")
        XCTAssertTrue(texts.contains("Skip for now"), "Expected Skip button in \(texts)")
        XCTAssertTrue(texts.contains("Start"), "Expected Start button in \(texts)")

        // While Screen Recording is missing, neither Continue anyway nor Start may complete onboarding.
        XCTAssertFalse(flow.canContinueAnyway)
        XCTAssertFalse(flow.canStart)
        flow.continueAnyway()
        flow.start()
        XCTAssertEqual(finishedCount.value, 0)
        XCTAssertFalse(settings.hasCompletedOnboarding)
        XCTAssertEqual(settings.aiActivationState, .unconfigured)

        // Skipping AI still keeps Start disabled while Screen Recording is denied.
        flow.skipAI()
        XCTAssertTrue(settings.isAISkipped)
        XCTAssertFalse(flow.canStart)
        flow.start()
        XCTAssertEqual(finishedCount.value, 0)
        XCTAssertFalse(settings.hasCompletedOnboarding)

        // Once required permissions are granted, Start succeeds with AI still skipped.
        perms.states[.screenRecording] = .granted
        controller.refreshPermissionsForTesting()
        XCTAssertTrue(flow.canStart)
        flow.start()

        XCTAssertEqual(finishedCount.value, 1)
        XCTAssertTrue(settings.hasCompletedOnboarding)
        XCTAssertTrue(settings.isAISkipped)
        XCTAssertFalse(settings.isAIActivated)
    }

    func testInMemoryDraftNeverTouchesDiskOrLiveProfile() {
        let (_, defaults) = makeDefaults(label: "in-memory-draft")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.skipAI()
        settings.setBaseURL("http://192.168.1.50:11434", for: .ollama)
        settings.setImageMode(.always, for: .ollama)

        let draft = AppSettings.makeInMemoryDraft(copying: settings)
        XCTAssertEqual(draft.providerBaseURLs["ollama"], "http://192.168.1.50:11434")
        XCTAssertEqual(draft.imageMode(for: .ollama), .always)

        draft.setBaseURL("", for: .ollama)
        draft.setImageMode(.never, for: .ollama)
        draft.selectProvider("codex")
        draft.model = "codex/gpt-6.3-astra"

        XCTAssertNil(draft.providerBaseURLs["ollama"])
        XCTAssertEqual(settings.providerBaseURLs["ollama"], "http://192.168.1.50:11434")
        XCTAssertEqual(settings.imageMode(for: .ollama), .always)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.aiActivationState, .skipped)

        // Put back in place (a discarded draft): every drafted field exactly as saved, the remembered models and
        // reasoning levels too, also when the saved ones are empty; selecting a service records no remembered model.
        let codexID = "codex/gpt-6.3-astra"
        if let other = draft.effortOptions(for: codexID).first(where: { $0 != draft.reasoningEffort(for: codexID) }) {
            draft.setReasoningEffort(other, for: codexID)
        }
        XCTAssertNotEqual(draft.providerModels, settings.providerModels)
        XCTAssertTrue(draft.restoreInMemoryDraft(from: settings))
        XCTAssertEqual(draft.model, settings.model)
        XCTAssertEqual(draft.providerModels, settings.providerModels)
        XCTAssertEqual(draft.codexEfforts, settings.codexEfforts)
        XCTAssertEqual(draft.providerBaseURLs, settings.providerBaseURLs)
        XCTAssertEqual(draft.providerImageModes, settings.providerImageModes)
        XCTAssertTrue(draft.restoreInMemoryDraft(from: settings, selectingProvider: ModelPreset.ollama.id))
        XCTAssertEqual(draft.model, "ollama/\(ModelPreset.ollama.defaultModel)")
        XCTAssertEqual(draft.providerModels, settings.providerModels)
        XCTAssertEqual(settings.model, "sonnet")
    }

    func testOnboardingCommitRejectsInUseConnectionPreservesDraftAndRestoresDefaultOnNilURL() async {
        let keys = APIKeyStore()
        keys.usesKeychain = false

        for lang in [InterfaceLanguage.polish, .english] {
            let (_, defaults) = makeDefaults(label: "onboarding-in-use-\(lang.rawValue)")
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            settings.setBaseURL("http://192.168.1.50:11434", for: .ollama)
            settings.setImageMode(.always, for: .ollama)
            settings.activateAI(model: "ollama/llama3")

            let busy = TestBox(true)
            settings.isConnectionInUse = { $0 == "ollama" && busy.value }

            let finishedCount = TestBox(0)
            let controller = OnboardingWindowController(
                settings: settings,
                claudeStatus: { ClaudeStatus() },
                permissions: MockOnboardingPermissions(),
                hotKeyName: "⌥Space",
                keys: keys,
                codexStatusProvider: { nil },
                makeProviderState: { self.makeStubProviderState() }
            )
            controller.onFinish = { finishedCount.value += 1 }
            controller.pagerForTesting.skip()

            let draft = controller.draftSettingsForTesting
            let flow = controller.flowForTesting
            let window = controller.windowForTesting
            flow.onAppear()

            // Edit draft: remove custom base URL (restoring default), change image mode and model.
            XCTAssertTrue(draft.setBaseURL("", for: .ollama))
            draft.setImageMode(.never, for: .ollama)
            draft.model = "ollama/qwen3.5"
            XCTAssertEqual(flow.providerState.baseURLDraft, "")

            // Another server and model: Start waits for that server's current list (the stub lists both models).
            XCTAssertFalse(flow.canStart)
            flow.providerState.refreshDraftModels(for: .ollama, settings: draft, keys: keys)
            await waitUntilTrue { flow.providerState.listServer != nil && !flow.providerState.refreshing }

            AccessibleTexts.enable(true)
            defer {
                AccessibleTexts.enable(false)
                window.close()
            }
            window.contentView?.layoutSubtreeIfNeeded()
            _ = AccessibleTexts.all(in: window)
            try? await Task.sleep(for: .milliseconds(30))
            let initialTexts = AccessibleTexts.all(in: window)
            let startTitle = L10n.tr("onboarding.footer.start", language: lang.resolved())
            XCTAssertTrue(initialTexts.contains(startTitle), "Missing '\(startTitle)' in \(initialTexts)")
            XCTAssertTrue(flow.canStart)

            flow.start()

            // While connection is busy: nothing committed, onboarding not finished, draft kept, error shown.
            XCTAssertEqual(finishedCount.value, 0)
            XCTAssertFalse(settings.hasCompletedOnboarding)
            XCTAssertEqual(settings.providerBaseURLs["ollama"], "http://192.168.1.50:11434")
            XCTAssertEqual(settings.imageMode(for: .ollama), .always)
            XCTAssertEqual(settings.model, "ollama/llama3")
            XCTAssertNil(draft.providerBaseURLs["ollama"])
            XCTAssertEqual(flow.providerState.baseURLDraft, "")
            XCTAssertEqual(draft.imageMode(for: .ollama), .never)
            XCTAssertEqual(draft.model, "ollama/qwen3.5")

            let expectedError = L10n.tr("provider.key.in_use", language: lang.resolved())
            XCTAssertEqual(flow.saveError, expectedError)
            try? await Task.sleep(for: .milliseconds(20))
            window.contentView?.layoutSubtreeIfNeeded()
            let errorTexts = AccessibleTexts.all(in: window)
            XCTAssertTrue(errorTexts.contains(expectedError), "Missing '\(expectedError)' in \(errorTexts)")

            // Once no longer busy: Start commits nil URL (restores default), image mode, model, and finishes.
            busy.value = false
            flow.start()

            XCTAssertEqual(finishedCount.value, 1)
            XCTAssertTrue(settings.hasCompletedOnboarding)
            XCTAssertNil(settings.providerBaseURLs["ollama"], "Cleared custom URL must restore default")
            XCTAssertEqual(settings.baseURL(for: .ollama), ModelPreset.ollama.baseURL)
            XCTAssertEqual(settings.imageMode(for: .ollama), .never)
            XCTAssertEqual(settings.model, "ollama/qwen3.5")
            XCTAssertTrue(settings.isAIActivated)
        }
    }

    func testOnboardingOnAppearPreservesEditedDraftAcrossReappearWithoutExternalSettingsChange() {
        let keys = APIKeyStore()
        keys.usesKeychain = false
        let (_, defaults) = makeDefaults(label: "onboarding-draft-reappear")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.setBaseURL("http://192.168.1.50:11434", for: .ollama)
        settings.setImageMode(.always, for: .ollama)
        settings.activateAI(model: "ollama/llama3")

        let controller = OnboardingWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus() },
            permissions: MockOnboardingPermissions(),
            hotKeyName: "⌥Space",
            keys: keys,
            codexStatusProvider: { nil },
            makeProviderState: { self.makeStubProviderState() }
        )
        let draft = controller.draftSettingsForTesting
        let flow = controller.flowForTesting
        flow.onAppear()

        XCTAssertTrue(draft.setBaseURL("", for: .ollama))
        draft.setImageMode(.never, for: .ollama)
        draft.model = "ollama/qwen3.5"

        // Re-running onAppear when settings did not change externally must preserve the draft and providerState.
        flow.onAppear()
        XCTAssertNil(draft.providerBaseURLs["ollama"])
        XCTAssertEqual(flow.providerState.baseURLDraft, "")
        XCTAssertEqual(draft.imageMode(for: .ollama), .never)
        XCTAssertEqual(draft.model, "ollama/qwen3.5")
        XCTAssertEqual(flow.selectedProviderTag, "ollama")
    }

    // MARK: - Onboarding: discarding the AI draft

    /// Waits (at most about a second) for state that work on the main actor sets, as `APIKeyStoreTests` does.
    private func waitUntilTrue(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private static let customID = ModelPreset.customOpenAI.id
    private static let addressA = URL(string: "https://a.example/v1")!
    private static let addressB = URL(string: "https://b.example/v1")!

    private func makeStubKeys(_ storage: StubAPIKeyStorage, settings: AppSettings) -> APIKeyStore {
        APIKeyStore(storage: storage, allowsEnvironment: false, environment: { [:] },
                    address: { [weak settings] in settings?.keyAddress(for: $0) })
    }

    private func makeOnboarding(_ settings: AppSettings, keys: APIKeyStore,
                                claudeCalls: TestBox<Int>? = nil,
                                listCalls: OSAllocatedUnfairLock<Int>? = nil) -> OnboardingWindowController {
        OnboardingWindowController(
            settings: settings,
            claudeStatus: {
                claudeCalls?.value += 1
                return ClaudeStatus()
            },
            permissions: MockOnboardingPermissions(),
            hotKeyName: "⌥Space",
            keys: keys,
            codexStatusProvider: { nil },
            makeProviderState: { self.makeStubProviderState(listCalls: listCalls) })
    }

    /// Saved: Other OpenAI-compatible API at address A, model "m", active, key "sk-old" for A.
    private func makeActiveCustomProvider(label: String) -> (AppSettings, StubAPIKeyStorage, APIKeyStore) {
        let (_, defaults) = makeDefaults(label: label)
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        XCTAssertTrue(settings.setBaseURL(Self.addressA.absoluteString, for: .customOpenAI))
        settings.activateAI(model: "\(Self.customID)/m")
        let storage = StubAPIKeyStorage()
        let keys = makeStubKeys(storage, settings: settings)
        XCTAssertEqual(keys.save("sk-old", for: Self.customID, address: Self.addressA), .done)
        return (settings, storage, keys)
    }

    func testOnboardingAsksBeforeClosingSwitchingOrSkippingAnEditedDraftAndKeepEditingKeepsIt() async {
        let keys = APIKeyStore()
        keys.usesKeychain = false
        let (_, defaults) = makeDefaults(label: "onboarding-discard-guard")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.setBaseURL("http://192.168.1.50:11434", for: .ollama)
        settings.activateAI(model: "ollama/llama3")
        let controller = makeOnboarding(settings, keys: keys)
        let draft = controller.draftSettingsForTesting
        let flow = controller.flowForTesting
        let window = controller.windowForTesting
        flow.onAppear()

        // Picking services is not an edit: nothing asks, and the active service unchanged offers nothing to use.
        flow.selectProvider(ModelPreset.openai.id)
        XCTAssertEqual(flow.selectedProviderTag, ModelPreset.openai.id)
        XCTAssertFalse(flow.hasUnsavedChanges)
        flow.selectProvider(ModelPreset.ollama.id)
        XCTAssertFalse(flow.hasUnsavedChanges)
        XCTAssertFalse(flow.offersUseModel)
        XCTAssertTrue(controller.windowShouldClose(window))
        XCTAssertNil(flow.pendingDiscardAction)

        XCTAssertTrue(draft.setBaseURL("http://192.168.1.60:11434", for: .ollama))
        XCTAssertTrue(flow.hasUnsavedChanges)
        // Another server: nothing to use until its current list has the model.
        XCTAssertFalse(flow.offersUseModel)
        flow.providerState.refreshDraftModels(for: .ollama, settings: draft, keys: keys)
        await waitUntilTrue { flow.providerState.listServer != nil && !flow.providerState.refreshing }
        XCTAssertTrue(flow.offersUseModel)
        // Picking the service already selected keeps the edit.
        flow.selectProvider(ModelPreset.ollama.id)
        XCTAssertNil(flow.pendingDiscardAction)
        XCTAssertEqual(draft.providerBaseURLs["ollama"], "http://192.168.1.60:11434")

        // The close button and ⌘W, Esc or code, another service, Skip, Continue anyway: each asks first, and
        // "Keep editing" keeps the draft.
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertEqual(flow.pendingDiscardAction, .closeWindow)
        flow.cancelDiscard()
        XCTAssertFalse(controller.requestClose())
        XCTAssertEqual(flow.pendingDiscardAction, .closeWindow)
        flow.cancelDiscard()
        flow.selectProvider(ModelPreset.openai.id)
        XCTAssertEqual(flow.pendingDiscardAction, .selectProvider(ModelPreset.openai.id))
        XCTAssertEqual(flow.selectedProviderTag, ModelPreset.ollama.id)
        flow.cancelDiscard()
        flow.skipAI()
        XCTAssertEqual(flow.pendingDiscardAction, .skipAI)
        flow.cancelDiscard()
        flow.continueAnyway()
        XCTAssertEqual(flow.pendingDiscardAction, .continueAnyway)
        flow.cancelDiscard()
        XCTAssertNil(flow.pendingDiscardAction)
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(draft.providerBaseURLs["ollama"], "http://192.168.1.60:11434")
        XCTAssertEqual(flow.providerState.baseURLDraft, "http://192.168.1.60:11434")

        // The view appearing again without a close keeps the draft.
        flow.onAppear()
        XCTAssertTrue(flow.hasUnsavedChanges)

        // Discarding for another service: nothing written, and the abandoned address isn't back on return.
        flow.selectProvider(ModelPreset.openai.id)
        flow.confirmDiscard()
        XCTAssertNil(flow.pendingDiscardAction)
        XCTAssertEqual(flow.selectedProviderTag, ModelPreset.openai.id)
        XCTAssertEqual(settings.providerBaseURLs["ollama"], "http://192.168.1.50:11434")
        XCTAssertEqual(settings.model, "ollama/llama3")
        XCTAssertEqual(draft.providerModels, settings.providerModels)
        flow.selectProvider(ModelPreset.ollama.id)
        XCTAssertFalse(flow.hasUnsavedChanges)
        XCTAssertEqual(draft.providerBaseURLs["ollama"], "http://192.168.1.50:11434")
        XCTAssertEqual(flow.providerState.baseURLDraft, "http://192.168.1.50:11434")
        window.close()
    }

    func testOnboardingConfirmedOrFinalCloseDropsTheDraftKeyAndResultsWithoutWritingAndReopensClean() async {
        let (settings, storage, keys) = makeActiveCustomProvider(label: "onboarding-discard-close")
        let savesBefore = storage.saves
        let claudeCalls = TestBox(0)
        let controller = makeOnboarding(settings, keys: keys, claudeCalls: claudeCalls)
        let draft = controller.draftSettingsForTesting
        let flow = controller.flowForTesting
        let window = controller.windowForTesting
        let state = flow.providerState
        flow.onAppear()
        XCTAssertFalse(flow.hasUnsavedChanges)
        XCTAssertFalse(flow.offersUseModel)

        // A new key for the same model and address is a change "Use model" offers.
        state.keyDraft = "sk-new"
        XCTAssertTrue(flow.hasUnsavedChanges)
        XCTAssertTrue(flow.offersUseModel)
        draft.model = "\(Self.customID)/n"
        state.testDraft(for: .customOpenAI, settings: draft, keys: keys)
        state.refreshDraftModels(for: .customOpenAI, settings: draft, keys: keys)
        // Both started (not refused before sending: that would leave them idle with no result).
        XCTAssertTrue(state.isTesting(model: "n"), "the test did not start")
        XCTAssertTrue(state.refreshing, "the list did not start")
        XCTAssertNil(state.listError, "the list was refused before sending")
        // Until both stubs answered, however long the first render of the window holds the main actor.
        await waitUntilTrue { !state.testing && !state.refreshing }
        XCTAssertEqual(state.testModel, "n", "the test was dropped or cleared meanwhile")
        XCTAssertNotNil(state.testResult)
        XCTAssertNil(state.listError)
        XCTAssertEqual(state.fetchedModels, ["llama3", "qwen3.5"])

        // Close button, then "Discard": the key, the model, the test and the list go; nothing is written.
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertEqual(flow.pendingDiscardAction, .closeWindow)
        flow.confirmDiscard()
        XCTAssertNil(flow.pendingDiscardAction)
        XCTAssertEqual(state.keyDraft, "")
        XCTAssertNil(state.testResult)
        XCTAssertTrue(state.fetchedModels.isEmpty)
        XCTAssertEqual(draft.model, "\(Self.customID)/m")
        XCTAssertEqual(draft.providerModels, settings.providerModels)
        XCTAssertEqual(draft.codexEfforts, settings.codexEfforts)
        XCTAssertEqual(flow.selectedProviderTag, Self.customID)
        XCTAssertFalse(flow.hasUnsavedChanges)
        XCTAssertEqual(storage.saves, savesBefore)
        XCTAssertEqual(storage.value(Self.customID), "sk-old")
        XCTAssertEqual(settings.model, "\(Self.customID)/m")

        // Edited again and closed for good (⌘W after the question, or from code): the same cleanup, and the window
        // shown again restores none of it. No Claude CLI check either.
        XCTAssertTrue(draft.setBaseURL(Self.addressB.absoluteString, for: .customOpenAI))
        state.customModel = "typed-id"
        XCTAssertTrue(flow.hasUnsavedChanges)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        flow.onAppear()
        XCTAssertFalse(flow.hasUnsavedChanges)
        XCTAssertEqual(draft.providerBaseURLs[Self.customID], Self.addressA.absoluteString)
        XCTAssertEqual(state.baseURLDraft, Self.addressA.absoluteString)
        XCTAssertEqual(state.customModel, "")
        XCTAssertEqual(settings.providerBaseURLs[Self.customID], Self.addressA.absoluteString)
        XCTAssertEqual(storage.saves, savesBefore)
        XCTAssertEqual(claudeCalls.value, 0)
    }

    func testOnboardingAfterAFailedSaveAnAddressChangeAnEmptiedKeyOrStartWriteNothing() {
        let (_, defaults) = makeDefaults(label: "onboarding-failed-save")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        let storage = StubAPIKeyStorage()
        let keys = makeStubKeys(storage, settings: settings)
        let finished = TestBox(0)
        let controller = makeOnboarding(settings, keys: keys)
        controller.onFinish = { finished.value += 1 }
        let draft = controller.draftSettingsForTesting
        let flow = controller.flowForTesting
        let state = flow.providerState
        flow.onAppear()

        flow.selectProvider(Self.customID)
        XCTAssertFalse(flow.hasUnsavedChanges)
        XCTAssertTrue(draft.setBaseURL(Self.addressA.absoluteString, for: .customOpenAI))
        draft.model = "\(Self.customID)/m"
        state.keyDraft = "sk-a"
        XCTAssertTrue(flow.canStart)

        // A refused save writes nothing and keeps the draft.
        storage.failsWrites = true
        flow.start()
        XCTAssertNotNil(flow.saveError)
        XCTAssertEqual(state.keyDraft, "sk-a")
        let saves = storage.saves

        // Then the address alone, Start, and an emptied key field: still nothing written.
        XCTAssertTrue(draft.setBaseURL(Self.addressB.absoluteString, for: .customOpenAI))
        XCTAssertEqual(state.keyDraft, "", "A typed key never follows another address")
        XCTAssertFalse(flow.canStart)
        flow.start()
        state.keyDraft = "sk-x"
        state.keyDraft = ""
        XCTAssertFalse(flow.canStart)
        flow.start()
        XCTAssertEqual(storage.saves, saves)
        XCTAssertNil(storage.value(Self.customID))
        XCTAssertFalse(settings.isAIActivated)
        XCTAssertNil(settings.providerBaseURLs[Self.customID])
        XCTAssertEqual(finished.value, 0)

        // Only an explicit Start with a key for the address the draft has saves, and only what changed.
        storage.failsWrites = false
        state.keyDraft = "sk-b"
        XCTAssertTrue(flow.canStart)
        flow.start()
        XCTAssertEqual(finished.value, 1)
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.model, "\(Self.customID)/m")
        XCTAssertEqual(settings.providerBaseURLs[Self.customID], Self.addressB.absoluteString)
        XCTAssertEqual(storage.value(Self.customID), "sk-b")
        XCTAssertEqual(storage.storedBinding(Self.customID), KeyBinding(provider: Self.customID, url: Self.addressB))
        XCTAssertTrue(settings.providerImageModes.isEmpty)
    }

    // MARK: - One activation rule: a task, a pause or a clip

    func testOnboardingWhileActivationIsBusyStartsSkipsAndSavesNothingAndKeepsTheDraft() {
        let (_, defaults) = makeDefaults(label: "onboarding-activation-busy")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        let busy = TestBox(true)
        settings.isActivationBusy = { busy.value }
        let storage = StubAPIKeyStorage()
        let keys = makeStubKeys(storage, settings: settings)
        let finished = TestBox(0)
        let controller = makeOnboarding(settings, keys: keys)
        controller.onFinish = { finished.value += 1 }
        let draft = controller.draftSettingsForTesting
        let flow = controller.flowForTesting
        let state = flow.providerState
        flow.onAppear()

        flow.selectProvider(Self.customID)
        XCTAssertTrue(draft.setBaseURL(Self.addressA.absoluteString, for: .customOpenAI))
        draft.model = "\(Self.customID)/m"
        state.keyDraft = "sk-a"
        XCTAssertTrue(flow.canStart)
        let busyMessage = L10n.tr("local_cmd.busy_task")

        // Start: refused before the key or anything else is written.
        flow.start()
        XCTAssertEqual(flow.saveError, busyMessage)
        XCTAssertEqual(storage.saves, 0)
        XCTAssertNil(storage.value(Self.customID))
        XCTAssertEqual(settings.aiActivationState, .unconfigured)
        XCTAssertNil(settings.providerBaseURLs[Self.customID])
        XCTAssertEqual(finished.value, 0)
        XCTAssertFalse(settings.hasCompletedOnboarding)

        // Skip: refused without asking to discard; the choice and the draft stay.
        flow.skipAI()
        XCTAssertEqual(flow.saveError, busyMessage)
        XCTAssertNil(flow.pendingDiscardAction)
        XCTAssertEqual(settings.aiActivationState, .unconfigured)
        XCTAssertEqual(flow.selectedProviderTag, Self.customID)
        XCTAssertEqual(state.keyDraft, "sk-a")
        XCTAssertEqual(draft.model, "\(Self.customID)/m")
        // A restart read with the same languages: a new AppSettings sets the app's language for everyone.
        XCTAssertEqual(AppSettings(defaults: defaults, preferredLanguages: ["en-US"]).aiActivationState, .unconfigured,
                       "nothing saved either")

        // Finishing reached anyway (a task started between Start and the finish): not completed, AI not skipped.
        flow.onFinish?()
        XCTAssertFalse(settings.hasCompletedOnboarding)
        XCTAssertEqual(settings.aiActivationState, .unconfigured)
        XCTAssertEqual(flow.saveError, busyMessage)
        XCTAssertEqual(finished.value, 0)

        // Once it ended, the old refusal doesn't stay: Skip asks about the draft as usual, Keep editing keeps it.
        busy.value = false
        flow.skipAI()
        XCTAssertNil(flow.saveError)
        XCTAssertEqual(flow.pendingDiscardAction, .skipAI)
        flow.cancelDiscard()
        XCTAssertEqual(state.keyDraft, "sk-a")

        // The same Start saves the key first and activates the model.
        flow.start()
        XCTAssertEqual(finished.value, 1)
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.model, "\(Self.customID)/m")
        XCTAssertEqual(storage.value(Self.customID), "sk-a")
        XCTAssertEqual(settings.providerBaseURLs[Self.customID], Self.addressA.absoluteString)
    }

    func testSettingsUseModelWhileActivationIsBusyWritesNoKeyButAnInactiveConnectionCanBeSaved() {
        let (_, defaults) = makeDefaults(label: "settings-activation-busy")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let busy = TestBox(true)
        settings.isActivationBusy = { busy.value }
        let storage = StubAPIKeyStorage()
        let keys = makeStubKeys(storage, settings: settings)
        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: UIClaudeStatusModel {
                ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true, authMethod: "claude.ai")
            },
            providerState: makeStubProviderState(),
            codexStatusProvider: { nil })

        center.inspectProvider(Self.customID)
        center.providerState.baseURLDraft = Self.addressA.absoluteString
        center.draftSettings.model = "\(Self.customID)/m"
        center.draftSettings.setImageMode(.never, for: .customOpenAI)

        // Save of an inactive connection is not an activation: allowed during the task.
        XCTAssertTrue(center.saveConfiguration())
        XCTAssertEqual(settings.providerBaseURLs[Self.customID], Self.addressA.absoluteString)
        XCTAssertEqual(settings.imageMode(for: .customOpenAI), .never)
        XCTAssertEqual(settings.model, "sonnet")

        // Use model: refused before the typed key is written; the draft keeps it. The key is typed after the save, so it
        // belongs to the saved address A, and this remote service needs no model list: the draft could be used now.
        center.providerState.keyDraft = "sk-typed"
        XCTAssertEqual(center.providerState.baseURLDraft, Self.addressA.absoluteString)
        XCTAssertTrue(center.canCommitInspectedProvider)
        let saves = storage.saves
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, L10n.tr("local_cmd.busy_task"))
        XCTAssertEqual(storage.saves, saves)
        XCTAssertNil(storage.value(Self.customID))
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.providerID, AppSettings.claudeProviderID)
        XCTAssertEqual(center.providerState.keyDraft, "sk-typed")
        XCTAssertEqual(AppSettings(defaults: defaults, preferredLanguages: ["en-US"]).model, "sonnet")

        // Once it ended, the same ready draft is used: key first, the model last.
        busy.value = false
        XCTAssertTrue(center.canCommitInspectedProvider)
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertNil(center.saveError)
        XCTAssertEqual(storage.value(Self.customID), "sk-typed")
        XCTAssertEqual(storage.storedBinding(Self.customID), KeyBinding(provider: Self.customID, url: Self.addressA))
        XCTAssertEqual(settings.model, "\(Self.customID)/m")
        XCTAssertTrue(settings.isAIActivated)
    }

    func testOnboardingStartNeverWritesBackAnotherWindowsChangeNorAppliesAnOldKeysDecisionToANewKey() async {
        // 1. A clean draft follows what another window saved: Start keeps that window's address and model.
        let keys = APIKeyStore()
        keys.usesKeychain = false
        let (_, defaults) = makeDefaults(label: "onboarding-follow-saved")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.setBaseURL("http://192.168.1.50:11434", for: .ollama)
        settings.activateAI(model: "ollama/llama3")
        let listCalls = OSAllocatedUnfairLock(initialState: 0)
        let clean = makeOnboarding(settings, keys: keys, listCalls: listCalls)
        clean.flowForTesting.onAppear()
        XCTAssertTrue(settings.setBaseURL("http://192.168.1.70:11434", for: .ollama))
        settings.activateAI(model: "ollama/qwen3.5")
        // The draft follows on the main queue: wait for that, not for a fixed time.
        await waitUntilTrue {
            clean.draftSettingsForTesting.providerBaseURLs["ollama"] == "http://192.168.1.70:11434"
                && clean.draftSettingsForTesting.model == "ollama/qwen3.5"
        }
        XCTAssertFalse(clean.flowForTesting.hasUnsavedChanges)
        XCTAssertEqual(clean.draftSettingsForTesting.providerBaseURLs["ollama"], "http://192.168.1.70:11434")
        XCTAssertEqual(clean.draftSettingsForTesting.model, "ollama/qwen3.5")
        // The server in use, left as it is, starts without being asked for its list again.
        XCTAssertTrue(clean.flowForTesting.aiReady)
        clean.flowForTesting.start()
        XCTAssertEqual(settings.providerBaseURLs["ollama"], "http://192.168.1.70:11434")
        XCTAssertEqual(settings.model, "ollama/qwen3.5")
        XCTAssertEqual(listCalls.withLock { $0 }, 0)

        // 2. An edited draft with a key typed for A while another window saved address B: Start stops before the
        // key is written, and nothing ends up half saved.
        let (s2, storage2, keys2) = makeActiveCustomProvider(label: "onboarding-conflict")
        let finished = TestBox(0)
        let dirty = makeOnboarding(s2, keys: keys2)
        dirty.onFinish = { finished.value += 1 }
        let flow2 = dirty.flowForTesting
        flow2.onAppear()
        flow2.providerState.keyDraft = "sk-new"
        let saves = storage2.saves
        XCTAssertTrue(s2.setBaseURL(Self.addressB.absoluteString, for: .customOpenAI))
        // AI skipped in another window: the view's sync (onChange and onAppear) keeps the edited draft.
        s2.skipAI()
        flow2.syncFromSettings()
        flow2.onAppear()
        XCTAssertEqual(flow2.selectedProviderTag, Self.customID)
        XCTAssertEqual(flow2.providerState.keyDraft, "sk-new")
        XCTAssertEqual(dirty.draftSettingsForTesting.providerBaseURLs[Self.customID], Self.addressA.absoluteString)
        XCTAssertTrue(flow2.hasConflictingSavedChange)
        flow2.start()
        XCTAssertEqual(flow2.saveError, L10n.tr("provider.detail.changed_elsewhere"))
        XCTAssertEqual(storage2.saves, saves)
        XCTAssertEqual(storage2.value(Self.customID), "sk-old")
        XCTAssertEqual(storage2.storedBinding(Self.customID), KeyBinding(provider: Self.customID, url: Self.addressA))
        XCTAssertEqual(s2.providerBaseURLs[Self.customID], Self.addressB.absoluteString)
        XCTAssertEqual(flow2.providerState.keyDraft, "sk-new", "The edit stays for the user to check")
        XCTAssertEqual(finished.value, 0)
        dirty.windowForTesting.close()

        // 3. A removal confirmed for the old key doesn't touch a key another window saved meanwhile.
        let (s3, storage3, keys3) = makeActiveCustomProvider(label: "onboarding-old-decision")
        let decided = makeOnboarding(s3, keys: keys3)
        let flow3 = decided.flowForTesting
        flow3.onAppear()
        flow3.providerState.stageKeyRemoval()
        XCTAssertTrue(flow3.hasUnsavedChanges)
        XCTAssertEqual(keys3.save("sk-other", for: Self.customID, address: Self.addressA), .done)
        XCTAssertNil(flow3.providerState.stagedKeyDecision)
        flow3.start()
        XCTAssertEqual(storage3.value(Self.customID), "sk-other")
        XCTAssertTrue(s3.isAIActivated)
        decided.windowForTesting.close()
        clean.windowForTesting.close()
    }

    func testOnboardingNewKeyForTheLocalServerInUseNeedsItsCurrentListBeforeStart() async {
        let (_, defaults) = makeDefaults(label: "onboarding-local-key")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.activateAI(model: "lmstudio/qwen3.5")
        let storage = StubAPIKeyStorage()
        let keys = makeStubKeys(storage, settings: settings)
        let listCalls = OSAllocatedUnfairLock(initialState: 0)
        let finished = TestBox(0)
        let controller = makeOnboarding(settings, keys: keys, listCalls: listCalls)
        controller.onFinish = { finished.value += 1 }
        defer { controller.windowForTesting.close() }
        let flow = controller.flowForTesting
        let state = flow.providerState
        flow.onAppear()

        // Left as it is, the server in use counts as ready without a request.
        XCTAssertEqual(flow.selectedProviderTag, ModelPreset.lmstudio.id)
        XCTAssertTrue(flow.aiReady)
        XCTAssertFalse(flow.offersUseModel)

        // A new key is another connection: neither Start nor a direct commit takes it before a list of this draft.
        state.keyDraft = "sk-local"
        XCTAssertTrue(flow.hasUnsavedChanges)
        XCTAssertFalse(flow.aiReady)
        XCTAssertFalse(flow.offersUseModel)
        XCTAssertFalse(flow.canStart)
        flow.start()
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        XCTAssertEqual(flow.saveError, L10n.format("provider.local.not_checked", ModelPreset.lmstudio.localizedTitle))
        XCTAssertEqual(finished.value, 0)
        XCTAssertNil(storage.value(ModelPreset.lmstudio.id))
        XCTAssertEqual(listCalls.withLock { $0 }, 0)

        // Once that server's list has the model, Start saves the key and keeps the model.
        state.refreshDraftModels(for: .lmstudio, settings: controller.draftSettingsForTesting, keys: keys)
        await waitUntilTrue { state.listServer != nil && !state.refreshing }
        XCTAssertEqual(listCalls.withLock { $0 }, 1)
        XCTAssertTrue(flow.offersUseModel)
        XCTAssertTrue(flow.canStart)
        flow.start()
        XCTAssertEqual(finished.value, 1)
        XCTAssertEqual(storage.value(ModelPreset.lmstudio.id), "sk-local")
        XCTAssertEqual(settings.model, "lmstudio/qwen3.5")
    }

    func testOnboardingAddressTypedBeforeItReachesTheDraftNeitherStartsNorCommitsThePreviousOne() async {
        // Ollama listed at A, then B typed in the field before the view saves it into the draft.
        let (_, defaults) = makeDefaults(label: "onboarding-typed-address")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        let keys = APIKeyStore()
        keys.usesKeychain = false
        let listCalls = OSAllocatedUnfairLock(initialState: 0)
        let finished = TestBox(0)
        let controller = makeOnboarding(settings, keys: keys, listCalls: listCalls)
        controller.onFinish = { finished.value += 1 }
        defer { controller.windowForTesting.close() }
        let draft = controller.draftSettingsForTesting
        let flow = controller.flowForTesting
        let state = flow.providerState
        let a = "http://192.168.1.50:11434", b = "http://192.168.1.60:11434"
        flow.onAppear()
        flow.selectProvider(ModelPreset.ollama.id)
        XCTAssertTrue(draft.setBaseURL(a, for: .ollama))
        draft.model = "ollama/llama3"
        state.refreshDraftModels(for: .ollama, settings: draft, keys: keys)
        await waitUntilTrue { state.listServer != nil && !state.refreshing }
        XCTAssertTrue(flow.canStart)

        state.baseURLDraft = b
        XCTAssertFalse(flow.aiReady)
        XCTAssertFalse(flow.offersUseModel)
        XCTAssertFalse(flow.canStart)
        flow.start()
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        XCTAssertEqual(flow.saveError, L10n.tr("provider.key.changed_meanwhile"))
        XCTAssertEqual(finished.value, 0)
        XCTAssertFalse(settings.isAIActivated)
        XCTAssertNil(settings.providerBaseURLs["ollama"])

        // Once the draft has B too, B's own list is needed and then Start uses B.
        XCTAssertTrue(draft.setBaseURL(b, for: .ollama))
        XCTAssertFalse(flow.canStart)
        state.refreshDraftModels(for: .ollama, settings: draft, keys: keys)
        await waitUntilTrue { state.listServer != nil && !state.refreshing }
        XCTAssertTrue(flow.canStart)
        flow.start()
        XCTAssertEqual(finished.value, 1)
        XCTAssertEqual(settings.providerBaseURLs["ollama"], b)
        XCTAssertEqual(settings.model, "ollama/llama3")
        XCTAssertEqual(listCalls.withLock { $0 }, 2)

        // A custom API server's address cleared in the field only: nothing to use, nothing written.
        let (s2, storage2, keys2) = makeActiveCustomProvider(label: "onboarding-cleared-address")
        let custom = makeOnboarding(s2, keys: keys2)
        defer { custom.windowForTesting.close() }
        let flow2 = custom.flowForTesting
        flow2.onAppear()
        XCTAssertTrue(flow2.aiReady)
        flow2.providerState.baseURLDraft = ""
        XCTAssertFalse(flow2.aiReady)
        XCTAssertFalse(flow2.offersUseModel)
        XCTAssertFalse(flow2.commitDraftAndActivateAI())
        XCTAssertEqual(s2.providerBaseURLs[Self.customID], Self.addressA.absoluteString)
        XCTAssertEqual(storage2.value(Self.customID), "sk-old")
    }

    func testSettingsAISectionRequiresConfirmedClaudeToReturnToDefaultSonnet() async {
        let keys = APIKeyStore()
        keys.usesKeychain = false
        let useTitle = L10n.tr("onboarding.ai.use_model", language: .english)

        // 1. Unconfirmed/signed-out Claude must NOT expose explicit activation or silently activate.
        let (_, d1) = makeDefaults(label: "settings-claude-unready")
        let s1 = AppSettings(defaults: d1, preferredLanguages: ["en-US"])
        s1.interfaceLanguage = .english
        s1.skipAI()
        let unreadyClaude = UIClaudeStatusModel(fetch: {
            ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: false)
        })
        let unreadyWindow = hostSettingsAI(settings: s1, keys: keys, claude: unreadyClaude)
        AccessibleTexts.enable(true)
        _ = AccessibleTexts.all(in: unreadyWindow)
        unreadyClaude.recheck()
        try? await Task.sleep(for: .milliseconds(40))
        unreadyWindow.contentView?.layoutSubtreeIfNeeded()
        let unreadyTexts = AccessibleTexts.all(in: unreadyWindow)
        XCTAssertFalse(unreadyTexts.contains(useTitle), "Unready Claude must not expose '\(useTitle)' in \(unreadyTexts)")
        XCTAssertFalse(SettingsAISectionView.canExplicitlyActivate(settings: s1, keys: keys, claudeReady: unreadyClaude.isReady, codexStatus: nil))
        XCTAssertFalse(SettingsAISectionView.explicitlyActivateIfAllowed(settings: s1, keys: keys, claudeReady: unreadyClaude.isReady, codexStatus: nil))
        XCTAssertFalse(s1.isAIActivated)
        XCTAssertTrue(s1.isAISkipped)
        AccessibleTexts.enable(false)
        unreadyWindow.close()

        // 2. Confirmed Claude allows explicit return to default Sonnet without silent activation beforehand.
        let (_, d2) = makeDefaults(label: "settings-claude-ready")
        let s2 = AppSettings(defaults: d2, preferredLanguages: ["en-US"])
        s2.interfaceLanguage = .english
        s2.skipAI()
        let readyClaude = UIClaudeStatusModel(fetch: {
            ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true, authMethod: "claude.ai")
        })
        let readyWindow = hostSettingsAI(settings: s2, keys: keys, claude: readyClaude)
        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            readyWindow.close()
        }
        _ = AccessibleTexts.all(in: readyWindow)
        readyClaude.recheck()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(s2.isAIActivated, "Status check must not silently activate AI")
        XCTAssertTrue(s2.isAISkipped)

        readyWindow.contentView?.layoutSubtreeIfNeeded()
        let readyTexts = AccessibleTexts.all(in: readyWindow)
        XCTAssertTrue(readyTexts.contains(useTitle), "Confirmed Claude must expose '\(useTitle)' in \(readyTexts)")
        XCTAssertTrue(SettingsAISectionView.canExplicitlyActivate(settings: s2, keys: keys, claudeReady: readyClaude.isReady, codexStatus: nil))
        XCTAssertTrue(SettingsAISectionView.explicitlyActivateIfAllowed(settings: s2, keys: keys, claudeReady: readyClaude.isReady, codexStatus: nil))

        XCTAssertTrue(s2.isAIActivated)
        XCTAssertEqual(s2.model, "sonnet")
    }

    func testCommandPanelOffscreenIsolatesDefaultKeyStoreAndObservesInjectedStore() async {
        let (_, defaults) = makeDefaults(label: "panel-keystore-isolation")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.skipAI()

        // Default offscreen panel ignores shared Keychain/environment and isolates model menu lookup.
        let offscreenPanel = CommandPanelController(settings: settings, offscreen: true)
        defer { offscreenPanel.hide() }
        XCTAssertFalse(offscreenPanel.model.modelSections.contains { $0.id == ModelPreset.openai.id })

        // Injected stub store drives both initial modelMenuSections and revision-triggered rebuilds.
        let storage = StubAPIKeyStorage()
        let stubKeys = APIKeyStore(
            storage: storage,
            allowsEnvironment: false,
            environment: { [:] },
            address: { [weak settings] in settings?.keyAddress(for: $0) }
        )
        let injectedPanel = CommandPanelController(settings: settings, offscreen: true, keys: stubKeys)
        defer { injectedPanel.hide() }

        XCTAssertFalse(injectedPanel.model.modelSections.contains { $0.id == ModelPreset.openai.id })
        let change = stubKeys.save("stub-test-key", for: ModelPreset.openai.id, address: settings.keyAddress(for: .openai))
        XCTAssertEqual(change, .done)

        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(injectedPanel.model.modelSections.contains { $0.id == ModelPreset.openai.id })
        XCTAssertFalse(offscreenPanel.model.modelSections.contains { $0.id == ModelPreset.openai.id })
    }

    private func hostSettingsAI(settings: AppSettings, keys: APIKeyStore, claude: UIClaudeStatusModel) -> NSWindow {
        let state = makeStubProviderState()
        let view = SettingsAISectionView(settings: settings, claude: claude, keys: keys, providerState: state)
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 520)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    func testOnboardingStartsOpenCodeOnlyWithTheProgramFoundAndItsModelListed() async {
        let (_, defaults) = makeDefaults(label: "onboarding-opencode")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        let keys = APIKeyStore()
        keys.usesKeychain = false
        // Stand-ins for `opencode models`, one answer per explicit refresh; no program runs, nothing is tested.
        let answers = OSAllocatedUnfairLock<[Result<[String], OpenCodeError>]>(initialState: [
            .failure(.notInstalled), .success(["mimo-v2.6-flash-free"]),
        ])
        let tests = OSAllocatedUnfairLock(initialState: 0)
        let controller = OnboardingWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus() },
            permissions: MockOnboardingPermissions(),
            hotKeyName: "⌥Space",
            keys: keys,
            codexStatusProvider: { nil },
            makeProviderState: {
                UIProviderSetupState(
                    testConnection: { _ in
                        tests.withLock { $0 += 1 }
                        return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "stub")
                    },
                    listProviderModels: { _, _ in
                        // An unexpected extra call fails safely instead of crashing on an empty array.
                        try answers.withLock { $0.isEmpty ? .failure(.failed("unexpected list")) : $0.removeFirst() }.get()
                    },
                    openCodeSignIn: { .absent })
            })
        let flow = controller.flowForTesting
        let draft = controller.draftSettingsForTesting
        flow.onAppear()
        flow.selectProvider(ModelPreset.opencode.id)
        func refresh() async {
            flow.providerState.refreshDraftModels(for: .opencode, settings: draft, keys: keys)
            await waitUntilTrue { flow.providerState.listServer != nil && !flow.providerState.refreshing }
        }

        // Unchecked, then no program, then a list without the default: Start writes nothing.
        XCTAssertFalse(flow.aiReady)
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        await refresh()
        XCTAssertFalse(flow.aiReady)
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        XCTAssertEqual(flow.saveError, L10n.tr("opencode.error.not_installed"))
        await refresh()
        XCTAssertFalse(flow.aiReady)
        XCTAssertFalse(settings.isAIActivated)

        // The listed model, picked without another list or a test, starts.
        draft.model = "opencode/mimo-v2.6-flash-free"
        XCTAssertTrue(flow.aiReady)
        XCTAssertTrue(flow.commitDraftAndActivateAI())
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.model, "opencode/mimo-v2.6-flash-free")
        XCTAssertEqual(answers.withLock { $0.count }, 0)
        XCTAssertEqual(tests.withLock { $0 }, 0)
    }

    func testOnboardingNeverStartsAnEditedCodexDraftOnAnotherChatGPTAccountButStartsAfterTheUsersOwnSignIn() {
        let (_, defaults) = makeDefaults(label: "onboarding-codex-account")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.interfaceLanguage = .english
        let keys = APIKeyStore()
        keys.usesKeychain = false
        // Two Codex accounts, both able to report ChatGPT; no CLI runs.
        let account = TestBox(CodexAccountMark(revision: 3, signedIn: false))
        let status = TestBox<CodexAccountStatus?>(.signedOut)
        let controller = OnboardingWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus() },
            permissions: MockOnboardingPermissions(),
            hotKeyName: "⌥Space",
            keys: keys,
            codexStatusProvider: { status.value },
            codexAccount: { account.value },
            makeProviderState: {
                UIProviderSetupState(
                    testConnection: { _ in ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "stub") },
                    listProviderModels: { _, _ in [] },
                    codexAccount: { (revision: account.value.revision, signedIn: account.value.signedIn) },
                    openCodeSignIn: { .absent })
            })
        defer { controller.windowForTesting.close() }
        let flow = controller.flowForTesting
        let draft = controller.draftSettingsForTesting
        flow.onAppear()
        flow.selectProvider(ModelPreset.codex.id)

        // Signed out: the edited draft doesn't start.
        draft.model = "codex/gpt-6.2-sol"
        XCTAssertTrue(flow.hasUnsavedChanges)
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        XCTAssertFalse(settings.isAIActivated)

        // The user's own first sign-in, back from the browser: the same account, so the edit starts.
        account.value = CodexAccountMark(revision: 3, signedIn: true)
        status.value = .chatGPT
        flow.refreshCodexStatus()
        XCTAssertFalse(flow.hasConflictingSavedChange)
        XCTAssertEqual(draft.model, "codex/gpt-6.2-sol")
        XCTAssertTrue(flow.commitDraftAndActivateAI())
        XCTAssertEqual(settings.model, "codex/gpt-6.2-sol")

        // Account A in use, another model in the draft; another window switches to account B, also ChatGPT.
        draft.model = "codex/gpt-6.3-astra"
        XCTAssertTrue(flow.hasUnsavedChanges)
        account.value = CodexAccountMark(revision: 4, signedIn: true)
        // Before its notice: nothing of the older edit is written.
        XCTAssertTrue(flow.hasConflictingSavedChange)
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        XCTAssertEqual(flow.saveError, L10n.tr("provider.detail.changed_elsewhere"))
        XCTAssertEqual(settings.model, "codex/gpt-6.2-sol")
        // After it: the edit stays as it is, still not written.
        flow.refreshCodexStatus()
        XCTAssertEqual(draft.model, "codex/gpt-6.3-astra")
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        XCTAssertEqual(settings.model, "codex/gpt-6.2-sol")

        // Another language: the English stop message goes; the choice and the edit stay.
        XCTAssertNotNil(flow.saveError)
        settings.interfaceLanguage = .polish
        XCTAssertNil(flow.saveError)
        XCTAssertEqual(flow.selectedProviderTag, ModelPreset.codex.id)
        XCTAssertEqual(draft.model, "codex/gpt-6.3-astra")
        settings.interfaceLanguage = .english

        // Discarded: the draft starts from account B, and the same choice now starts on the account there is now.
        XCTAssertFalse(flow.requestClose())
        XCTAssertEqual(flow.pendingDiscardAction, .closeWindow)
        flow.confirmDiscard()
        XCTAssertEqual(draft.model, "codex/gpt-6.2-sol")
        draft.model = "codex/gpt-6.3-astra"
        XCTAssertTrue(flow.commitDraftAndActivateAI())
        XCTAssertEqual(settings.model, "codex/gpt-6.3-astra")

        // Without an edit, another account is followed on its notice, without a question or a write.
        account.value = CodexAccountMark(revision: 5, signedIn: true)
        XCTAssertTrue(flow.hasConflictingSavedChange)
        flow.refreshCodexStatus()
        XCTAssertFalse(flow.hasConflictingSavedChange)
        XCTAssertNil(flow.pendingDiscardAction)
        XCTAssertEqual(settings.model, "codex/gpt-6.3-astra")
    }

    // MARK: - Legacy workMode migration to confirmEveryChange

    private static let legacyWorkModeKey = "workMode"
    private static let confirmEveryChangeKey = "confirmEveryChange"
    private static let legacyMigrationDoneKey = "migration.legacyWorkModeToConfirmEveryChange.v060"

    /// The whole preference domain, to prove that a launch wrote nothing.
    private func storedDomain(_ defaults: UserDefaults, _ name: String) -> NSDictionary {
        (defaults.persistentDomain(forName: name) ?? [:]) as NSDictionary
    }

    func testLegacyShowMeEnablesConfirmEveryChangeOnceEvenWhenPreviouslyFalse() {
        let cases: [(label: String, savedConfirm: Bool?)] = [
            ("unset", nil),
            ("explicit-false", false),
            ("explicit-true", true),
        ]
        for entry in cases {
            let (name, defaults) = makeDefaults(label: "legacy-show-me-\(entry.label)")
            defaults.set(true, forKey: "hasCompletedOnboarding")
            defaults.set("showMe", forKey: Self.legacyWorkModeKey)
            defaults.set("skipped", forKey: "aiActivationState")
            defaults.set(true, forKey: "migration.aiActivationState.v060")
            if let savedConfirm = entry.savedConfirm {
                defaults.set(savedConfirm, forKey: Self.confirmEveryChangeKey)
            }

            let settings = AppSettings(defaults: defaults)
            XCTAssertTrue(settings.confirmEveryChange, entry.label)
            XCTAssertEqual(defaults.object(forKey: Self.confirmEveryChangeKey) as? Bool, true, entry.label)
            XCTAssertEqual(defaults.object(forKey: Self.legacyMigrationDoneKey) as? Bool, true, entry.label)
            XCTAssertEqual(settings.aiActivationState, .skipped, "\(entry.label): must not activate AI")
            XCTAssertEqual(settings.appleSpeechConsent, .undecided, "\(entry.label): must not grant consent")

            // Once the user consciously turns confirmEveryChange off, restarting must not re-enforce it.
            settings.confirmEveryChange = false
            let restarted = AppSettings(defaults: defaults)
            XCTAssertFalse(restarted.confirmEveryChange, "\(entry.label): user choice persists across restart")
            XCTAssertEqual(defaults.object(forKey: Self.confirmEveryChangeKey) as? Bool, false, entry.label)
            XCTAssertFalse(storedDomain(defaults, name).count == 0)
        }
    }

    func testLegacyUnrecognizedOrDamagedWorkModeEnablesConfirmEveryChangeOnce() {
        let damaged: [(label: String, value: Any)] = [
            ("capitalized-doForMe", "DoForMe"),
            ("lowercase-showme", "showme"),
            ("unknown", "learn"),
            ("empty", ""),
            ("padded-doForMe", " doForMe"),
            ("padded-showMe", "showMe "),
            ("number", 1),
            ("bool", true),
            ("data", Data([0x01])),
            ("array", ["doForMe"]),
            ("dict", ["mode": "doForMe"]),
        ]
        for entry in damaged {
            let (_, defaults) = makeDefaults(label: "legacy-damaged-\(entry.label)")
            defaults.set(true, forKey: "hasCompletedOnboarding")
            defaults.set(entry.value, forKey: Self.legacyWorkModeKey)
            defaults.set(false, forKey: Self.confirmEveryChangeKey)

            let settings = AppSettings(defaults: defaults)
            XCTAssertTrue(settings.confirmEveryChange, "damaged value: \(entry.label)")
            XCTAssertEqual(defaults.object(forKey: Self.legacyMigrationDoneKey) as? Bool, true, entry.label)

            settings.confirmEveryChange = false
            let restarted = AppSettings(defaults: defaults)
            XCTAssertFalse(restarted.confirmEveryChange, "\(entry.label): must not re-enforce after opting out")
        }
    }

    func testInterruptedSetupWithoutModeAsksBeforeChangesUntilExplicitlyDisabled() {
        let (_, defaults) = makeDefaults(label: "interrupted-051")
        defaults.set(false, forKey: "hasCompletedOnboarding")
        defaults.set(false, forKey: Self.confirmEveryChangeKey)
        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.confirmEveryChange)
        XCTAssertFalse(settings.isAIActivated)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided)
        settings.confirmEveryChange = false
        XCTAssertFalse(AppSettings(defaults: defaults).confirmEveryChange)
    }

    func testLegacyDoForMeAndProfilesWithoutWorkModeAreUntouched() {
        let fixtures: [(label: String, values: [String: Any], expectedConfirm: Bool)] = [
            ("clean", [:], false),
            ("completed-051-no-key", ["hasCompletedOnboarding": true, "model": "haiku"], false),
            ("preview-activated-no-key", ["hasCompletedOnboarding": true, "model": "codex/gpt-6.3-astra",
                                          "aiActivationState": "activated", "migration.aiActivationState.v060": true], false),
            ("preview-skipped-no-key", ["hasCompletedOnboarding": true, "model": "sonnet",
                                        "aiActivationState": "skipped", "migration.aiActivationState.v060": true], false),
            ("doForMe-unset", [Self.legacyWorkModeKey: "doForMe"], false),
            ("doForMe-false", [Self.legacyWorkModeKey: "doForMe", Self.confirmEveryChangeKey: false], false),
            ("doForMe-true", [Self.legacyWorkModeKey: "doForMe", Self.confirmEveryChangeKey: true], true),
            ("no-key-true", [Self.confirmEveryChangeKey: true], true),
        ]
        for fixture in fixtures {
            let (name, defaults) = makeDefaults(label: "legacy-untouched-\(fixture.label)")
            for (key, value) in fixture.values { defaults.set(value, forKey: key) }
            let before = storedDomain(defaults, name)

            let settings = AppSettings(defaults: defaults)
            XCTAssertEqual(settings.confirmEveryChange, fixture.expectedConfirm, fixture.label)
            XCTAssertEqual(storedDomain(defaults, name), before, "\(fixture.label): launch must not mutate preferences")
            XCTAssertNil(defaults.object(forKey: Self.legacyMigrationDoneKey), fixture.label)
        }
    }

    func testInMemoryDraftDoesNotMigrateOrWriteConfirmEveryChange() {
        let (name, defaults) = makeDefaults(label: "legacy-draft-isolation")
        defaults.set("showMe", forKey: Self.legacyWorkModeKey)
        defaults.set(false, forKey: Self.confirmEveryChangeKey)
        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.confirmEveryChange)
        let before = storedDomain(defaults, name)

        let draft = AppSettings.makeInMemoryDraft(copying: settings)
        XCTAssertTrue(draft.confirmEveryChange)
        draft.confirmEveryChange = false
        XCTAssertEqual(storedDomain(defaults, name), before, "editing a draft must write nothing")
        XCTAssertTrue(settings.confirmEveryChange)

        XCTAssertTrue(draft.restoreInMemoryDraft(from: settings))
        XCTAssertTrue(draft.confirmEveryChange)
        XCTAssertEqual(storedDomain(defaults, name), before, "restoring a draft must write nothing")
    }

    func testUnifiedPromptReachesAgentSettingsAPIConfigurationsAndDrafts() {
        let (_, defaults) = makeDefaults(label: "unified-prompt-propagation")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.customInstructions = "Odpowiadaj po polsku"
        let modelID = "ollama/llama3"
        XCTAssertTrue(settings.activateAI(model: modelID))
        let keys = makeStubKeys(StubAPIKeyStorage(), settings: settings)
        let draft = AppSettings.makeInMemoryDraft(copying: settings)

        let expectedPrompt = SystemPrompt.build(customInstructions: "Odpowiadaj po polsku")
        let config = settings.apiModelConfig(for: modelID, apiKey: "")
        XCTAssertNotNil(config)
        XCTAssertEqual(config?.systemPrompt, expectedPrompt)
        XCTAssertEqual(config?.exampleUser, SystemPrompt.exampleUser)
        XCTAssertEqual(config?.exampleReply, SystemPrompt.exampleReply)
        let requested = try? settings.requestAPIConfig(keys: keys)
        XCTAssertEqual(requested?.systemPrompt, expectedPrompt)
        XCTAssertEqual(settings.agentSettings.customInstructions, "Odpowiadaj po polsku")
        XCTAssertEqual(settings.agentSettings(keys: keys).customInstructions, "Odpowiadaj po polsku")
        XCTAssertEqual(draft.apiModelConfig(for: modelID, apiKey: "")?.systemPrompt, expectedPrompt)
    }

    // MARK: - Anthropic 5.5 -> 5.6 migration

    private static let anthropic55To56DoneKey = "migration.anthropicModels55To56.v060"

    func testAnthropic55MigratesTo56OnceAndKeepsLaterManual55() {
        let cases: [(label: String, old: String, new: String)] = [
            ("sonnet", "claude-sonnet-5-5", "claude-sonnet-5-6"),
            ("opus", "claude-opus-5-5", "claude-opus-5-6"),
        ]
        for entry in cases {
            let (_, defaults) = makeDefaults(label: "anthropic-55-56-\(entry.label)")
            defaults.set("anthropic/\(entry.old)", forKey: "model")
            defaults.set(["anthropic": entry.old, "openrouter": "anthropic/claude-sonnet-5.5", "claude": "sonnet"],
                         forKey: "providerModels")

            let settings = AppSettings(defaults: defaults)
            XCTAssertEqual(settings.model, "anthropic/\(entry.new)", entry.label)
            XCTAssertEqual(settings.providerModels["anthropic"], entry.new, entry.label)
            XCTAssertEqual(settings.providerModels["openrouter"], "anthropic/claude-sonnet-5.5", entry.label)
            XCTAssertEqual(settings.providerModels["claude"], "sonnet", entry.label)
            XCTAssertEqual(defaults.object(forKey: Self.anthropic55To56DoneKey) as? Bool, true, entry.label)

            // Manual revert back to 5.5 must survive subsequent launches.
            settings.model = "anthropic/\(entry.old)"
            let restarted = AppSettings(defaults: defaults)
            XCTAssertEqual(restarted.model, "anthropic/\(entry.old)", "\(entry.label): manual revert survives restart")
            XCTAssertEqual(restarted.providerModels["anthropic"], entry.old, entry.label)
        }

        // Mixed active and remembered Anthropic selections migrate independently.
        let (_, mixedDefaults) = makeDefaults(label: "anthropic-55-56-mixed")
        mixedDefaults.set("anthropic/claude-opus-5-5", forKey: "model")
        mixedDefaults.set(["anthropic": "claude-sonnet-5-5"], forKey: "providerModels")
        let mixed = AppSettings(defaults: mixedDefaults)
        XCTAssertEqual(mixed.model, "anthropic/claude-opus-5-6")
        XCTAssertEqual(mixed.providerModels["anthropic"], "claude-sonnet-5-6")
        XCTAssertEqual(mixedDefaults.object(forKey: Self.anthropic55To56DoneKey) as? Bool, true)

        // Active 5.5 without a providerModels dictionary migrates model without inventing providerModels entries.
        let (_, noMapDefaults) = makeDefaults(label: "anthropic-55-56-no-map")
        noMapDefaults.set("anthropic/claude-sonnet-5-5", forKey: "model")
        let noMap = AppSettings(defaults: noMapDefaults)
        XCTAssertEqual(noMap.model, "anthropic/claude-sonnet-5-6")
        XCTAssertEqual(noMap.providerModels, [:])
        XCTAssertEqual(noMap.previouslyUsedProviders, [])
        XCTAssertEqual(noMapDefaults.object(forKey: Self.anthropic55To56DoneKey) as? Bool, true)

        // Inactive Anthropic remembered selection migrates while another provider stays active.
        let (_, inactiveDefaults) = makeDefaults(label: "anthropic-55-56-inactive")
        inactiveDefaults.set("sonnet", forKey: "model")
        inactiveDefaults.set(["anthropic": "claude-opus-5-5"], forKey: "providerModels")
        let inactive = AppSettings(defaults: inactiveDefaults)
        XCTAssertEqual(inactive.model, "sonnet")
        XCTAssertEqual(inactive.providerModels["anthropic"], "claude-opus-5-6")
        inactive.setRememberedModel("claude-opus-5-5", for: "anthropic")
        XCTAssertEqual(AppSettings(defaults: inactiveDefaults).providerModels["anthropic"], "claude-opus-5-5")
    }

    func testAnthropicMigrationLeavesHaikuOpenRouterClaudeAndCleanProfilesUntouched() {
        let fixtures: [(label: String, values: [String: Any], expectedModel: String)] = [
            ("clean", [:], "sonnet"),
            ("haiku-active", ["model": "anthropic/claude-haiku-5-5"], "anthropic/claude-haiku-5-5"),
            ("haiku-remembered", ["providerModels": ["anthropic": "claude-haiku-5-5"]], "sonnet"),
            ("openrouter-sonnet", ["model": "openrouter/anthropic/claude-sonnet-5.5"], "openrouter/anthropic/claude-sonnet-5.5"),
            ("openrouter-opus", ["model": "openrouter/anthropic/claude-opus-5.5"], "openrouter/anthropic/claude-opus-5.5"),
            ("custom-sonnet", ["model": "custom/claude-sonnet-5-5"], "custom/claude-sonnet-5-5"),
            ("claude-sonnet", ["model": "sonnet"], "sonnet"),
            ("claude-opus", ["model": "opus"], "opus"),
            ("other-remembered", ["providerModels": ["openrouter": "anthropic/claude-sonnet-5.5", "claude": "opus"]], "sonnet"),
            ("damaged-map", ["providerModels": "not-a-dictionary"], "sonnet"),
        ]
        for fixture in fixtures {
            let (name, defaults) = makeDefaults(label: "anthropic-untouched-\(fixture.label)")
            for (key, value) in fixture.values { defaults.set(value, forKey: key) }
            let before = storedDomain(defaults, name)

            let settings = AppSettings(defaults: defaults)
            XCTAssertEqual(settings.model, fixture.expectedModel, fixture.label)
            XCTAssertEqual(storedDomain(defaults, name), before, "\(fixture.label): launch must not mutate preferences")
            XCTAssertNil(defaults.object(forKey: Self.anthropic55To56DoneKey), fixture.label)
        }

        // Selecting 5.5 manually after starting from Haiku sets the flag so restart won't overwrite it.
        let (_, haikuDefaults) = makeDefaults(label: "anthropic-haiku-then-manual-55")
        haikuDefaults.set("anthropic/claude-haiku-5-5", forKey: "model")
        let haiku = AppSettings(defaults: haikuDefaults)
        haiku.model = "anthropic/claude-sonnet-5-5"
        XCTAssertEqual(haikuDefaults.object(forKey: Self.anthropic55To56DoneKey) as? Bool, true)
        XCTAssertEqual(AppSettings(defaults: haikuDefaults).model, "anthropic/claude-sonnet-5-5")

        // Remembering 5.5 manually after a clean launch also prevents overwriting on restart.
        let (_, cleanDefaults) = makeDefaults(label: "anthropic-clean-then-remember-55")
        let clean = AppSettings(defaults: cleanDefaults)
        clean.setRememberedModel("claude-opus-5-5", for: "anthropic")
        XCTAssertEqual(cleanDefaults.object(forKey: Self.anthropic55To56DoneKey) as? Bool, true)
        XCTAssertEqual(AppSettings(defaults: cleanDefaults).providerModels["anthropic"], "claude-opus-5-5")
    }

    func testAnthropicMigrationHandlesWhitespaceAndInMemoryDraft() {
        let (_, wsDefaults) = makeDefaults(label: "anthropic-whitespace")
        wsDefaults.set("  anthropic/claude-sonnet-5-5  ", forKey: "model")
        let ws = AppSettings(defaults: wsDefaults)
        XCTAssertEqual(ws.model, "anthropic/claude-sonnet-5-6")

        let (name, sourceDefaults) = makeDefaults(label: "anthropic-draft")
        let source = AppSettings(defaults: sourceDefaults)
        let before = storedDomain(sourceDefaults, name)
        let draft = AppSettings.makeInMemoryDraft(copying: source)
        draft.model = "anthropic/claude-sonnet-5-5"
        draft.setRememberedModel("claude-opus-5-5", for: "anthropic")
        XCTAssertEqual(storedDomain(sourceDefaults, name), before, "draft changes must not touch source defaults")
    }

    func testAnthropicOpus56RetentionFallbackPersistsOpus55AndSurvivesRestart() {
        // Active Anthropic Opus 5.6 switches to Opus 5.5, sets migration flag, and survives restart.
        let (_, activeDefaults) = makeDefaults(label: "anthropic-opus56-retention-active")
        activeDefaults.set("anthropic/claude-opus-5-6", forKey: "model")
        activeDefaults.set(["anthropic": "claude-opus-5-6"], forKey: "providerModels")
        let active = AppSettings(defaults: activeDefaults)
        let config = ModelPreset.anthropic.makeConfig(model: "claude-opus-5-6", apiKey: "sk-test", systemPrompt: "S")

        let message = active.handleAnthropicDataRetentionRefusal(for: config)
        XCTAssertEqual(message, HTTPModelErrors.dataRetentionSwitchedMessage)
        XCTAssertEqual(active.model, "anthropic/claude-opus-5-5")
        XCTAssertEqual(active.providerModels["anthropic"], "claude-opus-5-5")
        XCTAssertEqual(activeDefaults.object(forKey: Self.anthropic55To56DoneKey) as? Bool, true)

        let restarted = AppSettings(defaults: activeDefaults)
        XCTAssertEqual(restarted.model, "anthropic/claude-opus-5-5")
        XCTAssertEqual(restarted.providerModels["anthropic"], "claude-opus-5-5")

        // Inactive Anthropic remembered Opus 5.6 updates only the remembered choice with a truthful message.
        let (_, inactiveDefaults) = makeDefaults(label: "anthropic-opus56-retention-inactive")
        inactiveDefaults.set("sonnet", forKey: "model")
        inactiveDefaults.set(["anthropic": "claude-opus-5-6"], forKey: "providerModels")
        let inactive = AppSettings(defaults: inactiveDefaults)

        let rememberedMessage = inactive.handleAnthropicDataRetentionRefusal(for: config)
        XCTAssertEqual(rememberedMessage, HTTPModelErrors.dataRetentionRememberedMessage)
        XCTAssertNotEqual(rememberedMessage, HTTPModelErrors.dataRetentionSwitchedMessage)
        XCTAssertEqual(inactive.model, "sonnet")
        XCTAssertEqual(inactive.providerModels["anthropic"], "claude-opus-5-5")
        XCTAssertEqual(inactiveDefaults.object(forKey: Self.anthropic55To56DoneKey) as? Bool, true)
        XCTAssertEqual(AppSettings(defaults: inactiveDefaults).providerModels["anthropic"], "claude-opus-5-5")

        // If the user already moved to Sonnet 5.6 before a late refusal arrived, don't clobber Sonnet 5.6.
        let (_, movedDefaults) = makeDefaults(label: "anthropic-opus56-retention-moved")
        movedDefaults.set("anthropic/claude-sonnet-5-6", forKey: "model")
        movedDefaults.set(["anthropic": "claude-sonnet-5-6"], forKey: "providerModels")
        let moved = AppSettings(defaults: movedDefaults)
        XCTAssertEqual(moved.handleAnthropicDataRetentionRefusal(for: config), HTTPModelErrors.dataRetentionMessage)
        XCTAssertEqual(moved.model, "anthropic/claude-sonnet-5-6")
        XCTAssertEqual(moved.providerModels["anthropic"], "claude-sonnet-5-6")
    }

    func testAnthropicOpus56RetentionFallbackIgnoresOpenRouterAndCustomEndpoints() {
        let (_, defaults) = makeDefaults(label: "anthropic-opus56-retention-ignored")
        defaults.set("openrouter/anthropic/claude-opus-5.6", forKey: "model")
        let settings = AppSettings(defaults: defaults)

        let openRouter = ModelPreset.openrouter.makeConfig(model: "anthropic/claude-opus-5.6", apiKey: "sk-test", systemPrompt: "S")
        let customProxy = ModelPreset.custom.makeConfig(model: "claude-opus-5-6", apiKey: "sk-test", systemPrompt: "S",
                                                        baseURL: URL(string: "https://proxy.example.com")!)
        let customAtAnthropic = ModelPreset.custom.makeConfig(model: "claude-opus-5-6", apiKey: "sk-test", systemPrompt: "S",
                                                              baseURL: URL(string: "https://api.anthropic.com")!)
        let sonnet56 = ModelPreset.anthropic.makeConfig(model: "claude-sonnet-5-6", apiKey: "sk-test", systemPrompt: "S")

        XCTAssertNil(settings.handleAnthropicDataRetentionRefusal(for: openRouter))
        XCTAssertNil(settings.handleAnthropicDataRetentionRefusal(for: customProxy))
        XCTAssertNil(settings.handleAnthropicDataRetentionRefusal(for: customAtAnthropic))
        XCTAssertNil(settings.handleAnthropicDataRetentionRefusal(for: sonnet56))
        XCTAssertNil(settings.applyAnthropicOpus55Fallback(modelID: "openrouter/anthropic/claude-opus-5.6"))
        XCTAssertNil(settings.applyAnthropicOpus55Fallback(modelID: "custom/claude-opus-5-6"))
        XCTAssertNil(settings.applyAnthropicOpus55Fallback(modelID: "anthropic/claude-opus-5-60"))
        XCTAssertNil(settings.applyAnthropicOpus55Fallback(modelID: "anthropic/other-opus-5-6-preview"))
        XCTAssertEqual(settings.model, "openrouter/anthropic/claude-opus-5.6")
        XCTAssertNil(settings.providerModels["anthropic"])
        XCTAssertNil(defaults.object(forKey: Self.anthropic55To56DoneKey))
    }
}

@MainActor
private final class TestBox<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

private final class StubAPIKeyStorage: APIKeyStorage {
    private var entries: [String: (value: String, binding: KeyBinding)] = [:]
    /// Every save is refused (a Keychain that says no).
    var failsWrites = false
    /// Save attempts, refused ones included.
    private(set) var saves = 0

    func value(_ account: String) -> String? { entries[account]?.value }
    func storedBinding(_ account: String) -> KeyBinding? { entries[account]?.binding }

    func readValue(account: String) -> KeychainStore.ReadResult {
        guard let entry = entries[account] else { return .notFound }
        return .found(entry.value, .bound(entry.binding))
    }

    func lookUp(account: String) -> KeychainStore.Presence {
        guard let entry = entries[account] else { return .absent }
        return .present(.bound(entry.binding))
    }

    func save(_ value: String, binding: KeyBinding, account: String) -> Bool {
        saves += 1
        guard !failsWrites else { return false }
        entries[account] = (value, binding)
        return true
    }

    func bind(_ binding: KeyBinding, account: String) -> Bool {
        guard let existing = entries[account] else { return false }
        entries[account] = (existing.value, binding)
        return true
    }

    func delete(account: String) -> Bool {
        entries.removeValue(forKey: account) != nil
    }
}

@MainActor
private final class SpyPanelDelegate: PanelDelegate {
    let settings: AppSettings
    var submitted: [String] = []
    var settingsRequests = 0
    var aiSetupRequests = 0

    init(settings: AppSettings) { self.settings = settings }

    func panelSubmitted(_ text: String) { submitted.append(text) }
    func panelRequestedStop() {}
    func panelToggledVoice() {}
    func panelCancelledVoice() {}
    func panelRequestedNewConversation() {}
    func panelRequestedSettings() { settingsRequests += 1 }
    func panelRequestedAISetup() { aiSetupRequests += 1 }
    func panelSelectedModel(_ modelID: String) { settings.activateAI(model: modelID) }
}

private struct InertKeychainMigrator: KeychainMigrating {
    func listAccounts(service: String) -> Result<[String], RenameMigration.KeychainOutcome> { .failure(.finished) }
    func exists(service: String, account: String) -> Bool { false }
    func readValue(service: String, account: String) -> Result<Data?, RenameMigration.KeychainOutcome> { .success(nil) }
    func add(_ value: Data, service: String, account: String) -> Bool { true }
}

@MainActor
private final class MockOnboardingPermissions: PermissionsProviding {
    var states: [PermissionKind: PermissionState] = [
        .screenRecording: .granted,
        .accessibility: .granted,
        .microphone: .notDetermined,
        .speechRecognition: .notDetermined,
    ]

    func state(_ kind: PermissionKind) -> PermissionState { states[kind] ?? .notDetermined }
    func request(_ kind: PermissionKind) async -> PermissionState { state(kind) }
    func openSystemSettings(_ kind: PermissionKind) {}
}
