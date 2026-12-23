import AppKit
import os
import SwiftUI
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

@MainActor
final class CodexProviderTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var keys: APIKeyStore!

    override func setUp() {
        super.setUp()
        suiteName = "app.glide.tests.codex.\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        // Keys in memory only: never the Keychain, never a GLIDE_*_API_KEY from the environment.
        keys = APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] },
                           address: { [weak settings] in settings?.keyAddress(for: $0) })
    }

    override func tearDown() {
        L10n.setSelection(.system)
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        settings = nil
        keys = nil
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - ProviderSetup

    func testCodexIsUsableWithoutAPIKeyAndNeverNeedsKey() {
        let codex = ModelPreset.codex
        XCTAssertEqual(ModelPreset.preset(id: "codex"), codex)
        XCTAssertEqual(codex.backend, .codex)
        XCTAssertTrue(settings.isProviderUsable(codex, keys: keys))
        XCTAssertFalse(settings.requiresAPIKey(codex))
    }

    func testCodexSetupProblemAndSelectedAPIConfigWithIsolatedSettings() throws {
        settings.model = ModelChoice.apiID(preset: .codex, model: "gpt-6.3-astra")

        XCTAssertNil(settings.apiSetupProblem(keys: keys))
        let config = try XCTUnwrap(settings.selectedAPIConfig(keys: keys))
        XCTAssertEqual(config.backend, .codex)
        XCTAssertEqual(config.model, "gpt-6.3-astra")
        XCTAssertEqual(config.apiKey, "")
        XCTAssertNil(config.validationError())

        settings.model = ModelChoice.apiID(preset: .codex, model: "")
        let problem = try XCTUnwrap(settings.apiSetupProblem(keys: keys))
        XCTAssertTrue(problem.contains("Choose a model"), "Unexpected problem: \(problem)")

        // Existing Claude Code behavior stays untouched.
        settings.model = "haiku"
        XCTAssertNil(settings.apiSetupProblem(keys: keys))
        XCTAssertNil(settings.selectedAPIConfig(keys: keys))
    }

    func testModelMenuSectionsIncludesCodexWhenActivatedOrSavedAndPreservesClaudeAndOpenAI() {
        let codex = ModelPreset.codex

        // Fresh profile, nothing installed: no section without evidence, Claude Code included.
        let initial = settings.modelMenuSections(keys: keys, codexInstalled: false)
        XCTAssertFalse(initial.contains(where: { $0.id == AppSettings.claudeProviderID }),
                       "Claude Code needs evidence too: \(initial.map(\.id))")
        XCTAssertFalse(initial.contains(where: { $0.id == "codex" }))

        // Claude Code found by its files (the shared CLI check, faked here) is evidence enough: detected, not configured.
        settings.cliInstallCheck = { $0 == AppSettings.claudeProviderID }
        let withClaude = settings.modelMenuSections(keys: keys, codexInstalled: false)
        XCTAssertEqual(withClaude.first?.id, AppSettings.claudeProviderID)
        XCTAssertEqual(withClaude.first?.evidence, .detected)
        settings.cliInstallCheck = { _ in false }

        // Only browsing Codex or OpenAI (AI not activated) lists neither, even with a remembered model.
        settings.selectProvider("codex")
        XCTAssertFalse(settings.modelMenuSections(keys: keys, codexInstalled: false).contains(where: { $0.id == "codex" }))
        settings.selectProvider("openai")
        XCTAssertFalse(settings.isAIActivated)
        XCTAssertFalse(settings.modelMenuSections(keys: keys).contains(where: { $0.id == "openai" }))

        // Activating Codex lists it as active; its choices only with a confirmed ChatGPT session.
        settings.activateAI(model: "codex/gpt-6.3-astra")
        let withCodex = settings.modelMenuSections(keys: keys, codexInstalled: false, codexStatus: { .chatGPT })
        let codexSection = withCodex.first(where: { $0.id == "codex" })
        XCTAssertEqual(codexSection?.evidence, .active)
        XCTAssertEqual(codexSection?.title, codex.title)
        XCTAssertTrue(codexSection?.choices.contains(where: { $0.id == "codex/gpt-6.3-astra" }) ?? false)
        XCTAssertTrue(codexSection?.choices.contains(where: { $0.id == "codex/gpt-6.2-sol" }) ?? false)
        // Not confirmed (not read yet, unavailable, signed out): the section and the model in use stay, no choices.
        let notChecked = codex.localizedTitle + " · " + L10n.tr("codex.status.not_checked")
        for (status, title) in [(nil, notChecked), (.unavailable, notChecked), (.signedOut, codex.localizedTitle)]
            as [(CodexAccountStatus?, String)] {
            let section = settings.modelMenuSections(keys: keys, codexInstalled: false, codexStatus: { status })
                .first(where: { $0.id == "codex" })
            XCTAssertEqual(section?.evidence, .active, "\(String(describing: status))")
            XCTAssertEqual(section?.title, title, "\(String(describing: status))")
            XCTAssertEqual(section?.choices, [], "\(String(describing: status))")
            XCTAssertEqual(section?.offersCodexAccountCheck, true, "\(String(describing: status))")
        }
        XCTAssertEqual(settings.model, "codex/gpt-6.3-astra", "the menu changes no choice")

        // Custom Codex model is also surfaced in the menu.
        settings.model = "codex/gpt-6.4-preview"
        let withCustom = settings.modelMenuSections(keys: keys, codexInstalled: false, codexStatus: { .chatGPT })
        XCTAssertTrue(
            withCustom.first(where: { $0.id == "codex" })?.choices.contains(where: { $0.id == "codex/gpt-6.4-preview" }) ?? false
        )

        // Switching back to Claude keeps Codex as a saved connection and keeps Claude intact.
        settings.activateAI(model: "sonnet")
        let afterClaude = settings.modelMenuSections(keys: keys, codexInstalled: false)
        XCTAssertEqual(afterClaude.first?.id, AppSettings.claudeProviderID)
        XCTAssertEqual(afterClaude.first?.evidence, .active)
        XCTAssertTrue(afterClaude.first?.choices.contains(where: { $0.id == "haiku" }) ?? false)
        XCTAssertEqual(afterClaude.first(where: { $0.id == "codex" })?.evidence, .configured)
        XCTAssertFalse(afterClaude.contains(where: { $0.id == "openai" }), "browsed, never saved")

        // The same after a restart.
        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        let afterRestart = reloaded.modelMenuSections(keys: keys, codexInstalled: false)
        XCTAssertEqual(Array(afterRestart.map(\.id).prefix(2)), [AppSettings.claudeProviderID, "codex"])
        // After a restart, before any account read: saved and listed, unchecked, nothing to pick.
        let savedCodex = reloaded.modelMenuSections(keys: keys, codexInstalled: false, codexStatus: { nil })
            .first(where: { $0.id == "codex" })
        XCTAssertEqual(savedCodex?.evidence, .configured)
        XCTAssertEqual(savedCodex?.title, notChecked)
        XCTAssertEqual(savedCodex?.choices, [])
        XCTAssertFalse(afterRestart.contains(where: { $0.id == "openai" }))

        // Choosing OpenAI API produces an OpenAI section while preserving Claude and Codex.
        settings.activateAI(model: "openai/gpt-5.4-mini")
        let withOpenAI = settings.modelMenuSections(keys: keys, codexInstalled: false)
        XCTAssertEqual(withOpenAI.first?.id, AppSettings.claudeProviderID)
        XCTAssertEqual(withOpenAI.first(where: { $0.id == "openai" })?.evidence, .active)
        XCTAssertTrue(withOpenAI.contains(where: { $0.id == "codex" }))
    }

    // MARK: - UIProviderSetup & UIProviderSetupState

    /// The editor's state for these tests: a fixed signed-in Codex account (revision 1), no OpenCode sign-in file and
    /// notices of its own, so nothing here reads this computer's Codex tracker or files, nor follows the app's
    /// activation. A request a test doesn't answer itself answers at once, without a program or a server.
    private func makeState(
        testConnection: @escaping UIProviderSetupState.ConnectionTester = { _ in
            ModelConnectionTest(ok: false, firstTokenMs: nil, totalMs: nil, message: "not part of this test")
        },
        listProviderModels: @escaping UIProviderSetupState.ModelsLister = { _, _ in [] }
    ) -> UIProviderSetupState {
        UIProviderSetupState(testConnection: testConnection, listProviderModels: listProviderModels,
                             codexAccount: { (revision: 1, signedIn: true) },
                             openCodeSignIn: { .absent }, notifications: NotificationCenter())
    }

    func testUIProviderSetupShowsRefreshModelsInSettingsAndHidesKeyFieldForCodex() {
        let codex = ModelPreset.codex
        let state = makeState()
        state.reset(for: codex, settings: settings)
        let setup = UIProviderSetup(preset: codex, settings: settings, keys: keys, state: state, compact: false)

        XCTAssertTrue(setup.isCodex)
        XCTAssertFalse(setup.showsKeyField)
        XCTAssertTrue(setup.showsRefreshModels)
        XCTAssertTrue(setup.canList)
        XCTAssertNil(setup.testBlocker)
        XCTAssertEqual(setup.modelOptions, codex.models)

        // Onboarding (compact) keeps the picker + custom model without refresh, matching other presets.
        let onboardingSetup = UIProviderSetup(preset: codex, settings: settings, keys: keys, state: state, compact: true)
        XCTAssertFalse(onboardingSetup.showsRefreshModels)

        // Empty model blocks test connection with a model prompt (never an API key prompt).
        settings.model = "codex/"
        let blocker = setup.testBlocker ?? ""
        XCTAssertTrue(blocker.contains("Choose a model"), "Unexpected blocker: \(blocker)")
        XCTAssertFalse(blocker.lowercased().contains("key"))

        // Existing OpenAI API setup keeps key field and model refresh.
        let openAIState = makeState()
        openAIState.reset(for: .openai, settings: settings)
        let openAISetup = UIProviderSetup(preset: .openai, settings: settings, keys: keys, state: openAIState, compact: false)
        XCTAssertFalse(openAISetup.isCodex)
        XCTAssertTrue(openAISetup.showsKeyField)
        XCTAssertTrue(openAISetup.showsRefreshModels)
        XCTAssertNotNil(openAISetup.testBlocker)
    }

    func testRefreshModelsForCodexUsesModelListWithEmptyKeyAndUpdatesOptions() async throws {
        let codex = ModelPreset.codex
        settings.selectProvider("codex")

        let captured = OSAllocatedUnfairLock<[(HTTPModelConfig, URL?)]>(initialState: [])
        let state = makeState(listProviderModels: { config, modelsURL in
            captured.withLock { $0.append((config, modelsURL)) }
            return ["gpt-6.3-astra", "gpt-6.4-codex"]
        })
        state.reset(for: codex, settings: settings)
        let setup = UIProviderSetup(preset: codex, settings: settings, keys: keys, state: state, compact: false)

        setup.refreshModels()
        for _ in 0..<50 where state.refreshing {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertFalse(state.refreshing)
        XCTAssertNil(state.listError)
        XCTAssertEqual(state.fetchedModels, ["gpt-6.3-astra", "gpt-6.4-codex"])
        XCTAssertTrue(setup.modelOptions.contains("gpt-6.4-codex"))

        let calls = captured.withLock { $0 }
        XCTAssertEqual(calls.count, 1)
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.0.backend, .codex)
        XCTAssertEqual(call.0.apiKey, "")
        XCTAssertNil(call.1)

        // Errors from Codex model listing surface in listError without crashing.
        let failingState = makeState(listProviderModels: { _, _ in
            throw ModelListingError(message: "Codex isn't signed in.")
        })
        failingState.reset(for: codex, settings: settings)
        let failingSetup = UIProviderSetup(preset: codex, settings: settings, keys: keys, state: failingState, compact: false)
        failingSetup.refreshModels()
        for _ in 0..<50 where failingState.refreshing {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(failingState.refreshing)
        XCTAssertEqual(failingState.listError, "Codex isn't signed in.")

        // An empty list suggests typing a model name instead.
        let emptyState = makeState(listProviderModels: { _, _ in [] })
        emptyState.reset(for: codex, settings: settings)
        let emptySetup = UIProviderSetup(preset: codex, settings: settings, keys: keys, state: emptyState, compact: false)
        emptySetup.refreshModels()
        for _ in 0..<50 where emptyState.refreshing {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(emptyState.refreshing)
        XCTAssertTrue(emptyState.listError?.contains("listed no models") ?? false)
    }

    func testUIProviderSetupModelSelectionUpdatesSettingsAndClearsTestResult() async throws {
        let codex = ModelPreset.codex
        let state = makeState(testConnection: { config in
            ModelConnectionTest(ok: true, firstTokenMs: 10, totalMs: 20, message: "Connected to \(config.model)")
        })
        settings.selectProvider("codex")
        state.reset(for: codex, settings: settings)
        let setup = UIProviderSetup(preset: codex, settings: settings, keys: keys, state: state, compact: false)

        setup.runTest()
        for _ in 0..<50 where state.testing {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(state.testResult)
        XCTAssertEqual(state.testModel, codex.defaultModel)

        setup.selectModel("gpt-6.2-sol")
        XCTAssertEqual(settings.model, "codex/gpt-6.2-sol")
        XCTAssertNil(state.testResult)
        XCTAssertNil(state.testModel)

        state.customModel = "  gpt-6.4-experimental  "
        setup.useCustomModel()
        XCTAssertEqual(settings.model, "codex/gpt-6.4-experimental")
        XCTAssertEqual(state.customModel, "")
        XCTAssertNil(state.testResult)
    }

    func testRunTestInvokesConnectionTesterWithEmptyAPIKeyAndGuardsProviderSwitch() async throws {
        let codex = ModelPreset.codex
        let capturedConfigs = OSAllocatedUnfairLock<[HTTPModelConfig]>(initialState: [])
        let state = makeState(testConnection: { config in
            capturedConfigs.withLock { $0.append(config) }
            return ModelConnectionTest(
                ok: true,
                firstTokenMs: 42,
                totalMs: 88,
                message: "Connected to Codex (\(config.model)). First token in 42 ms."
            )
        })
        settings.selectProvider("codex")
        state.reset(for: codex, settings: settings)
        let setup = UIProviderSetup(preset: codex, settings: settings, keys: keys, state: state, compact: false)

        setup.runTest()
        XCTAssertTrue(state.testing)

        for _ in 0..<50 where state.testing {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertFalse(state.testing)
        let recorded = capturedConfigs.withLock { $0 }
        XCTAssertEqual(recorded.count, 1)
        let sent = try XCTUnwrap(recorded.first)
        XCTAssertEqual(sent.backend, .codex)
        XCTAssertEqual(sent.model, codex.defaultModel)
        XCTAssertEqual(sent.apiKey, "")
        XCTAssertEqual(state.testResult?.ok, true)
        XCTAssertEqual(state.testModel, codex.defaultModel)

        // Switching providers while a test is running drops the stale result.
        let delayedState = makeState(testConnection: { _ in
            try? await Task.sleep(for: .milliseconds(40))
            return ModelConnectionTest(ok: true, firstTokenMs: 10, totalMs: 20, message: "late")
        })
        delayedState.reset(for: codex, settings: settings)
        let delayedConfig = try XCTUnwrap(settings.selectedAPIConfig(keys: keys))
        delayedState.test(delayedConfig)
        delayedState.reset(for: .openai, settings: settings)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(delayedState.testResult)
        XCTAssertFalse(delayedState.testing)
    }

    func testModelChangeDuringConnectionTestDropsStaleResultAndProtectsNewModelResult() async throws {
        let codex = ModelPreset.codex
        let continuations = OSAllocatedUnfairLock<[String: CheckedContinuation<ModelConnectionTest, Never>]>(initialState: [:])
        let state = makeState(testConnection: { config in
            await withCheckedContinuation { continuation in
                continuations.withLock { $0[config.model] = continuation }
            }
        })
        settings.selectProvider("codex")
        settings.model = "codex/gpt-6.3-astra"
        state.reset(for: codex, settings: settings)
        let setup = UIProviderSetup(preset: codex, settings: settings, keys: keys, state: state, compact: false)

        // 1. Start a test for model A, switch to model B before it finishes: stale outcome must not appear.
        setup.runTest()
        for _ in 0..<50 where continuations.withLock({ $0["gpt-6.3-astra"] == nil }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(state.isTesting(model: "gpt-6.3-astra"))

        setup.selectModel("gpt-6.2-sol")
        XCTAssertFalse(state.testing)
        XCTAssertFalse(state.isTesting(model: "gpt-6.2-sol"))
        XCTAssertNil(state.testResult)

        let firstContinuation = try XCTUnwrap(continuations.withLock { $0.removeValue(forKey: "gpt-6.3-astra") })
        firstContinuation.resume(returning: ModelConnectionTest(ok: true, firstTokenMs: 5, totalMs: 10, message: "Stale gpt-6.3-astra"))
        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertNil(state.testResult)
        XCTAssertNil(state.testResult(for: "gpt-6.2-sol"))
        XCTAssertNil(state.testResult(for: "gpt-6.3-astra"))
        XCTAssertFalse(state.testing)

        // 2. Start a test for model A, switch to model B and start a test for model B.
        // Model B finishes first; when model A finishes afterwards, it must NOT overwrite model B's result.
        setup.selectModel("gpt-6.3-astra")
        setup.runTest()
        for _ in 0..<50 where continuations.withLock({ $0["gpt-6.3-astra"] == nil }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        setup.selectModel("gpt-6.2-sol")
        setup.runTest()
        for _ in 0..<50 where continuations.withLock({ $0["gpt-6.2-sol"] == nil }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        let contB = try XCTUnwrap(continuations.withLock { $0.removeValue(forKey: "gpt-6.2-sol") })
        contB.resume(returning: ModelConnectionTest(ok: true, firstTokenMs: 15, totalMs: 25, message: "Connected to gpt-6.2-sol"))
        for _ in 0..<50 where state.testing {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(state.testResult?.message, "Connected to gpt-6.2-sol")
        XCTAssertEqual(state.testModel, "gpt-6.2-sol")

        let contA = try XCTUnwrap(continuations.withLock { $0.removeValue(forKey: "gpt-6.3-astra") })
        contA.resume(returning: ModelConnectionTest(ok: false, firstTokenMs: nil, totalMs: 99, message: "Stale error for gpt-6.3-astra"))
        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertFalse(state.testing)
        XCTAssertEqual(state.testModel, "gpt-6.2-sol")
        XCTAssertEqual(state.testResult?.message, "Connected to gpt-6.2-sol")
        XCTAssertEqual(state.testResult(for: "gpt-6.2-sol")?.message, "Connected to gpt-6.2-sol")
        XCTAssertNil(state.testResult(for: "gpt-6.3-astra"))
        XCTAssertNil(state.testResult(for: "gpt-6.1-sol"))
    }

    func testHTTPModelSessionTestConnectionValidatesCodexEmptyModelWithoutSubprocess() async {
        let emptyModelConfig = HTTPModelConfig(backend: .codex, baseURL: ModelPreset.codex.baseURL, model: "  ", systemPrompt: "")
        let outcome = await HTTPModelSession.testConnection(emptyModelConfig)
        XCTAssertFalse(outcome.ok)
        XCTAssertTrue(outcome.message.contains("Choose a Codex model"), "Unexpected message: \(outcome.message)")
    }

    func testPrivacyNoteDescribesOpenAIScreenTransmissionWithoutKeychainOrPasswordPromise() {
        let note = settings.privacyNote(for: .codex)
        XCTAssertTrue(note.contains("Codex"))
        XCTAssertTrue(note.contains("OpenAI"))
        XCTAssertTrue(note.contains("ChatGPT"))
        XCTAssertFalse(note.contains("password fields"))
        XCTAssertFalse(note.contains("Keychain"))

        let openAINote = settings.privacyNote(for: .openai)
        XCTAssertTrue(openAINote.contains("Keychain"))
        XCTAssertTrue(openAINote.contains("OpenAI"))
        XCTAssertFalse(openAINote.contains("password fields never are"))
        XCTAssertTrue(openAINote.contains("Screenshots"))
        XCTAssertTrue(note.contains("global Codex instructions"))
    }

    func testUIProviderSetupRendersInSettingsAndOnboardingModes() {
        let codex = ModelPreset.codex
        let state = makeState()
        state.reset(for: codex, settings: settings)

        for compact in [false, true] {
            let view = Form {
                UIProviderSetup(preset: codex, settings: settings, keys: keys, state: state, compact: compact)
            }
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 480, height: 360)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 0)
        }
    }

    // MARK: - DebugCommands

    func testDebugProviderShowsOnlyRealEndpoints() {
        XCTAssertEqual(ModelPreset.codex.makeConfig(systemPrompt: "").debugProvider, "Codex")
        XCTAssertEqual(ModelPreset.opencode.makeConfig(systemPrompt: "").debugProvider, "OpenCode")
        let api = ModelPreset.openai.makeConfig(systemPrompt: "")
        XCTAssertEqual(api.debugProvider, "\(api.providerName) (\(api.baseURL.absoluteString))")
    }

    // MARK: - Base URL with secrets

    func testABaseURLWithCredentialsAQueryOrAFragmentIsRefusedBeforeItIsStored() {
        let preset = ModelPreset.customOpenAI
        let saved = "https://gw.example.com/v1"
        XCTAssertTrue(settings.setBaseURL(saved, for: preset))
        for address in ["https://user:secret@gw.example.com/v1", "user:secret@gw.example.com/v1",
                        "https://token@gw.example.com/v1", "http://user:secret@localhost:1234/v1",
                        "https://gw.example.com/v1?key=secret", "https://gw.example.com/v1?",
                        "https://gw.example.com/v1#secret", "https://gw.example.com/v1#"] {
            XCTAssertNil(AppSettings.parseBaseURL(address), address)
            XCTAssertFalse(settings.setBaseURL(address, for: preset), address)
            // The refusal comes before any write: the previous address stays, in memory and in UserDefaults.
            XCTAssertEqual(settings.providerBaseURLs[preset.id], saved, address)
            XCTAssertEqual(defaults.dictionary(forKey: "providerBaseURLs") as? [String: String], [preset.id: saved], address)
            XCTAssertEqual(settings.baseURL(for: preset).absoluteString, saved, address)
        }
        // Hosts, ports, paths and plain http on this Mac and the local network stay as they were.
        for (typed, expected) in [("https://api.minimaxi.com/anthropic", "https://api.minimaxi.com/anthropic"),
                                  ("localhost:11434", "http://localhost:11434"),
                                  ("192.168.1.20:8000/v1", "http://192.168.1.20:8000/v1"),
                                  ("macmini:1234/v1", "http://macmini:1234/v1"),
                                  ("gw.example.com:8443/v1/", "https://gw.example.com:8443/v1/")] {
            XCTAssertEqual(AppSettings.parseBaseURL(typed)?.absoluteString, expected, typed)
        }
        XCTAssertTrue(settings.setBaseURL("", for: preset))
        XCTAssertNil(settings.providerBaseURLs[preset.id])
    }

    func testAnOldBaseURLWithCredentialsKeepsItsServerAndNeverShowsTheSecret() throws {
        let preset = ModelPreset.customOpenAI
        let legacy = "https://user:secret@gw.example.com/v1?key=token#frag"
        defaults.set([preset.id: legacy], forKey: "providerBaseURLs")
        let restarted = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])

        // Read as before: no fallback to the preset's placeholder, no rewrite.
        XCTAssertFalse(restarted.needsBaseURL(preset))
        XCTAssertEqual(restarted.baseURL(for: preset).host, "gw.example.com")
        XCTAssertFalse(restarted.setBaseURL("https://other:pw@evil.example.com/v1", for: preset))
        XCTAssertEqual(restarted.providerBaseURLs[preset.id], legacy)
        XCTAssertEqual(defaults.dictionary(forKey: "providerBaseURLs") as? [String: String], [preset.id: legacy])
        XCTAssertTrue(restarted.setBaseURL(legacy, for: preset), "the stored address is not a new write")

        let config = try XCTUnwrap(restarted.apiModelConfig(for: ModelChoice.apiID(preset: preset, model: "m"), apiKey: ""))
        let shown = config.debugProvider
        for secret in ["user", "secret", "token", "frag"] {
            XCTAssertFalse(shown.contains(secret), shown)
        }
        XCTAssertTrue(shown.contains("https://gw.example.com/v1"), shown)
    }

    func testDebugBaseURLWithASecretIsRefusedWithoutRepeatingIt() throws {
        let options = DebugOptions(arguments: ["Glide", "--base-url", "https://user:secret@gw.example.com/v1?key=token"])
        XCTAssertNil(options.baseURL)
        let problem = try XCTUnwrap(options.problem)
        for secret in ["secret", "token", "gw.example.com"] {
            XCTAssertFalse(problem.contains(secret), problem)
        }
        XCTAssertEqual(DebugOptions(arguments: ["Glide", "--base-url", "localhost:1234/v1"]).baseURL?.absoluteString,
                       "http://localhost:1234/v1")
    }

    func testDebugOptionsAndModelListingForCodexUseMockedListWithoutKeychainOrHTTP() async throws {
        let codex = ModelPreset.codex
        XCTAssertEqual(try DebugOptions.apiKey(for: codex, baseURL: nil, settings: settings, keys: keys), "")
        XCTAssertEqual(try DebugOptions.apiKey(for: codex, baseURL: URL(string: "https://example.com"), settings: settings, keys: keys), "")

        let result = DebugOptions.apiConfig(for: "codex/gpt-6.3-astra", baseURL: nil, settings: settings)
        XCTAssertNil(result.problem)
        let config = try XCTUnwrap(result.config)
        XCTAssertEqual(config.backend, .codex)
        XCTAssertEqual(config.model, "gpt-6.3-astra")
        XCTAssertEqual(config.apiKey, "")

        let captured = OSAllocatedUnfairLock<[(HTTPModelConfig, URL?)]>(initialState: [])
        var lines: [String] = []
        let exitCode = await ModelListing.run(
            arguments: ["Glide", "--list-models", "codex"],
            settings: settings,
            listProviderModels: { cfg, modelsURL in
                captured.withLock { $0.append((cfg, modelsURL)) }
                return ["gpt-6.3-astra", "gpt-6.4-codex"]
            },
            emit: { lines.append($0) }
        )

        XCTAssertEqual(exitCode, 0)
        let calls = captured.withLock { $0 }
        XCTAssertEqual(calls.count, 1)
        let listedConfig = try XCTUnwrap(calls.first)
        XCTAssertEqual(listedConfig.0.backend, .codex)
        XCTAssertEqual(listedConfig.0.apiKey, "")
        XCTAssertNil(listedConfig.1)
        XCTAssertEqual(lines, ["2 models from Codex:", "gpt-6.3-astra", "gpt-6.4-codex"])
        XCTAssertFalse(lines.joined(separator: "\n").contains("127.0.0.1"))

        var errorLines: [String] = []
        let errorCode = await ModelListing.run(
            arguments: ["Glide", "--list-models", "codex"],
            settings: settings,
            listProviderModels: { _, _ in
                throw ModelListingError(message: "Codex isn't signed in.")
            },
            emit: { errorLines.append($0) }
        )
        XCTAssertEqual(errorCode, 1)
        XCTAssertEqual(errorLines, ["error: Codex isn't signed in."])
    }
}
