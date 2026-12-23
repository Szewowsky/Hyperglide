import Foundation
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// A value the services read and the test changes, from any thread.
private final class ReadinessBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Holds a service until the test lets it go: the test changes state while the check waits, without any pause.
private actor ReadinessGate {
    /// A service reached the gate.
    private(set) var entered = false
    private var isOpen = false
    private var passers: [CheckedContinuation<Void, Never>] = []

    /// Called by the service: says it is waiting, then waits for `open`.
    func pass() async {
        entered = true
        guard !isOpen else { return }
        await withCheckedContinuation { passers.append($0) }
    }

    func open() {
        isOpen = true
        passers.forEach { $0.resume() }
        passers = []
    }
}

/// `AppSettings.modelReadinessProblem`: the one check before a model is used, on isolated preferences, keys in memory
/// and stand-in services (no CLI, no server, no account). Measures which service was asked, for which target, and
/// that nothing in the settings changed.
@MainActor
final class ModelReadinessTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var keys: APIKeyStore!

    private let claudeCalls = ReadinessBox<[String]>([])
    private let codexCalls = ReadinessBox(0)
    private let openCodeCalls = ReadinessBox(0)
    private let listCalls = ReadinessBox<[HTTPModelConfig]>([])
    private let codexMark = ReadinessBox(CodexAccountMark(revision: 1, signedIn: true))
    private let signIn = ReadinessBox(OpenCodeSignInMark.absent)

    override func setUp() async throws {
        try await super.setUp()
        suite = "app.glide.tests.readiness.\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suite)!
        settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        // Keys in memory only: never the Keychain, never a GLIDE_*_API_KEY from the environment.
        keys = APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] },
                           address: { [weak settings] in settings?.keyAddress(for: $0) })
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        settings = nil
        defaults = nil
        keys = nil
        try await super.tearDown()
    }

    /// Services that record every call; `gate` holds the one being checked until the test opens it.
    private func services(claude: ClaudeStatus = ClaudeStatus(cliPath: "/opt/claude/bin/claude", version: "2.1.0", loggedIn: true),
                          codex: CodexAccountStatus = .chatGPT,
                          openCodeModels: Result<[String], Error> = .success(["deepseek-v4.1-flash-free"]),
                          models: Result<[String], Error> = .success([]),
                          gate: ReadinessGate? = nil) -> ModelReadinessServices {
        let claudeCalls = claudeCalls, codexCalls = codexCalls, openCodeCalls = openCodeCalls, listCalls = listCalls
        let codexMark = codexMark, signIn = signIn
        return ModelReadinessServices(
            claudeStatus: { path in
                claudeCalls.value.append(path)
                await gate?.pass()
                return claude
            },
            codexAccount: {
                codexCalls.value += 1
                await gate?.pass()
                return codex
            },
            codexAccountMark: { codexMark.value },
            listOpenCodeModels: {
                openCodeCalls.value += 1
                await gate?.pass()
                return try openCodeModels.get()
            },
            openCodeSignIn: { signIn.value },
            listModels: { config, _ in
                listCalls.value.append(config)
                await gate?.pass()
                return try models.get()
            })
    }

    private var askedNothing: Bool {
        claudeCalls.value.isEmpty && codexCalls.value == 0 && openCodeCalls.value == 0 && listCalls.value.isEmpty
    }

    private var accountChanged: String { L10n.tr("provider.account.changed_during_check") }
    private var changedElsewhere: String { L10n.tr("provider.detail.changed_elsewhere") }

    /// Waits for the service to hold at `gate`, at most a few seconds: a check that ended before it (a precondition the
    /// test didn't meet) fails the test instead of hanging it.
    private func entered(_ gate: ReadinessGate, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 {
            if await gate.entered { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("the service never waited at the gate", file: file, line: line)
    }

    /// The check changed nothing: no activation, no save, the bar's model as it was.
    private func assertUntouched(model: String = "sonnet", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(settings.model, model, file: file, line: line)
        XCTAssertTrue(settings.isAIActivated, file: file, line: line)
        XCTAssertEqual(settings.savedProviders, [AppSettings.claudeProviderID], file: file, line: line)
    }

    // MARK: Claude Code

    func testClaudeCodeNeedsItsOwnPathCheckedAndASessionItConfirms() async throws {
        settings.claudePath = "  /opt/claude/bin/claude "
        let ready = try await settings.modelReadinessProblem(forModel: "haiku", keys: keys, services: services())
        XCTAssertNil(ready)
        XCTAssertEqual(claudeCalls.value, ["/opt/claude/bin/claude"], "the configured path, once, as given")

        let signedOut = ClaudeStatus(cliPath: "/opt/claude/bin/claude", version: "2.1.0", loggedIn: false)
        let refused = try await settings.modelReadinessProblem(forModel: "haiku", keys: keys,
                                                               services: services(claude: signedOut))
        XCTAssertEqual(refused, L10n.tr("app.hint.claude_signed_out"))

        let missing = try await settings.modelReadinessProblem(forModel: "haiku", keys: keys,
                                                               services: services(claude: ClaudeStatus()))
        XCTAssertEqual(missing, L10n.tr("claude.status.not_installed_detail"))
        XCTAssertEqual(codexCalls.value + openCodeCalls.value + listCalls.value.count, 0)
        assertUntouched()
    }

    func testClaudeCodeAnswerForAnotherPathNeverStands() async throws {
        settings.claudePath = "/opt/claude/bin/claude"
        let gate = ReadinessGate()
        let check = Task { @MainActor [settings, keys] in
            try await settings!.modelReadinessProblem(forModel: "haiku", keys: keys!, services: self.services(gate: gate))
        }
        await entered(gate)
        settings.claudePath = "/usr/local/bin/claude"
        await gate.open()
        let result = try await check.value
        XCTAssertEqual(result, changedElsewhere, "a confirmed session of the earlier path says nothing of this one")
        assertUntouched()
    }

    // MARK: Codex

    func testCodexIsReadyOnlyWithAChatGPTAccountConfirmedForQuickSelection() async throws {
        let ready = try await settings.modelReadinessProblem(forModel: "codex/gpt-6.3-astra", keys: keys,
                                                            services: services())
        XCTAssertNil(ready)
        XCTAssertEqual(codexCalls.value, 1)

        for status in [CodexAccountStatus.signedOut, .apiKey, .unavailable, .notInstalled, .programFailed,
                       .updateRequired, .otherAccount(.unknown), .configurationRejected(setting: nil)] {
            let problem = try await settings.modelReadinessProblem(forModel: "codex/gpt-6.3-astra", keys: keys,
                                                                  services: services(codex: status))
            XCTAssertEqual(problem, CodexAccountDisplay.status(status).title, "\(status)")
        }
        XCTAssertTrue(claudeCalls.value.isEmpty && openCodeCalls.value == 0 && listCalls.value.isEmpty)
        assertUntouched()
    }

    func testCodexAnotherAccountWhileWaitingStopsItButTheFirstReadAndAnEndedSessionDoNot() async throws {
        // Another account signs in while the check waits: its answer belongs to the earlier one.
        codexMark.value = CodexAccountMark(revision: 1, signedIn: true)
        var gate = ReadinessGate()
        var check = Task { @MainActor [settings, keys] in
            try await settings!.modelReadinessProblem(forModel: "codex/gpt-6.3-astra", keys: keys!,
                                                      services: self.services(gate: gate))
        }
        await entered(gate)
        codexMark.value = CodexAccountMark(revision: 2, signedIn: true)
        await gate.open()
        var result = try await check.value
        XCTAssertEqual(result, accountChanged)

        // The first account ever read is the one the check was asked for.
        codexMark.value = CodexAccountMark(revision: 0, signedIn: false)
        gate = ReadinessGate()
        check = Task { @MainActor [settings, keys] in
            try await settings!.modelReadinessProblem(forModel: "codex/gpt-6.3-astra", keys: keys!,
                                                      services: self.services(gate: gate))
        }
        await entered(gate)
        codexMark.value = CodexAccountMark(revision: 1, signedIn: true)
        await gate.open()
        result = try await check.value
        XCTAssertNil(result)

        // The check finds the session gone itself: that is what the user is told.
        codexMark.value = CodexAccountMark(revision: 3, signedIn: true)
        gate = ReadinessGate()
        check = Task { @MainActor [settings, keys] in
            try await settings!.modelReadinessProblem(forModel: "codex/gpt-6.3-astra", keys: keys!,
                                                      services: self.services(codex: .signedOut, gate: gate))
        }
        await entered(gate)
        codexMark.value = CodexAccountMark(revision: 3, signedIn: false)
        await gate.open()
        result = try await check.value
        XCTAssertEqual(result, CodexAccountDisplay.status(.signedOut).title)
        assertUntouched()
    }

    // MARK: OpenCode

    func testOpenCodeNeedsItsModelOnTheListItsProgramGivesNowAndASignInFileThatStaysTheSame() async throws {
        let model = "opencode/deepseek-v4.1-flash-free"
        signIn.value = .present(device: 1, inode: 2, size: 3, seconds: 4, nanoseconds: 5)
        let ready = try await settings.modelReadinessProblem(forModel: model, keys: keys, services: services())
        XCTAssertNil(ready)
        XCTAssertEqual(openCodeCalls.value, 1, "one list, which finds the program itself")

        // "x" and "opencode/x" are the same model; another provider's name is kept whole.
        let aliased = try await settings.modelReadinessProblem(
            forModel: model, keys: keys, services: services(openCodeModels: .success(["opencode/deepseek-v4.1-flash-free"])))
        XCTAssertNil(aliased)
        let other = "opencode/github-copilot/gpt-5.4-mini"
        let otherListed = try await settings.modelReadinessProblem(
            forModel: other, keys: keys, services: services(openCodeModels: .success(["github-copilot/gpt-5.4-mini"])))
        XCTAssertNil(otherListed)
        let otherMissing = try await settings.modelReadinessProblem(
            forModel: other, keys: keys, services: services(openCodeModels: .success(["gpt-5.4-mini"])))
        XCTAssertEqual(otherMissing, LocalModelAvailability.modelMissing("github-copilot/gpt-5.4-mini").message(presetID: "opencode"))

        // No program, an empty list, a list without the model, a failed list: four answers, none a throw.
        let missing = try await settings.modelReadinessProblem(
            forModel: model, keys: keys, services: services(openCodeModels: .failure(OpenCodeError.notInstalled)))
        XCTAssertEqual(missing, L10n.tr("opencode.error.not_installed"))
        let empty = try await settings.modelReadinessProblem(forModel: model, keys: keys,
                                                             services: services(openCodeModels: .success([])))
        XCTAssertEqual(empty, L10n.tr("provider.opencode.empty_list"))
        let gone = try await settings.modelReadinessProblem(forModel: model, keys: keys,
                                                            services: services(openCodeModels: .success(["hy4-flash-free"])))
        XCTAssertEqual(gone, LocalModelAvailability.modelMissing("deepseek-v4.1-flash-free").message(presetID: "opencode"))
        let failed = try await settings.modelReadinessProblem(
            forModel: model, keys: keys,
            services: services(openCodeModels: .failure(OpenCodeError.failed(L10n.tr("opencode.error.list_failed")))))
        XCTAssertEqual(failed, L10n.tr("opencode.error.list_failed"))
        let raw = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "http://127.0.0.1:4096/raw?secret"])
        let unknown = try await settings.modelReadinessProblem(forModel: model, keys: keys,
                                                               services: services(openCodeModels: .failure(raw)))
        XCTAssertEqual(unknown, L10n.tr("opencode.error.list_failed"), "never the error's own words")

        // A file that can't be looked at: nothing is known of the account, and nothing is run for it.
        signIn.value = .unknown
        openCodeCalls.value = 0
        let unverified = try await settings.modelReadinessProblem(forModel: model, keys: keys, services: services())
        XCTAssertEqual(unverified, L10n.tr("provider.opencode.account_unverified"))
        XCTAssertEqual(openCodeCalls.value, 0)

        // Another sign-in while waiting.
        signIn.value = .absent
        let gate = ReadinessGate()
        let check = Task { @MainActor [settings, keys] in
            try await settings!.modelReadinessProblem(forModel: model, keys: keys!, services: self.services(gate: gate))
        }
        await entered(gate)
        signIn.value = .present(device: 1, inode: 9, size: 3, seconds: 4, nanoseconds: 5)
        await gate.open()
        let changed = try await check.value
        XCTAssertEqual(changed, accountChanged)
        XCTAssertTrue(claudeCalls.value.isEmpty && codexCalls.value == 0 && listCalls.value.isEmpty, "no HTTP list, no test")
        assertUntouched()
    }

    // MARK: Local servers

    func testOllamaNeedsTheModelOnTheCurrentListOfItsOwnAddress() async throws {
        XCTAssertTrue(settings.setBaseURL("http://macmini.local:11434", for: .ollama))
        let ready = try await settings.modelReadinessProblem(forModel: "ollama/llama3", keys: keys,
                                                            services: services(models: .success(["LLama3:latest"])))
        XCTAssertNil(ready, "no tag is :latest, case ignored")
        XCTAssertEqual(listCalls.value.map { "\($0.baseURL.host ?? ""):\($0.baseURL.port ?? 0)" }, ["macmini.local:11434"],
                       "asked of the configured address, once")

        let missing = try await settings.modelReadinessProblem(forModel: "ollama/llama3", keys: keys,
                                                               services: services(models: .success(["qwen3:8b"])))
        XCTAssertEqual(missing, LocalModelAvailability.modelMissing("llama3").message(presetID: "ollama"))

        let empty = try await settings.modelReadinessProblem(forModel: "ollama/llama3", keys: keys,
                                                             services: services(models: .success([])))
        XCTAssertEqual(empty, LocalModelAvailability.emptyList.message(presetID: "ollama"))

        let down = ModelListingError(message: "Couldn't reach Ollama.")
        let unavailable = try await settings.modelReadinessProblem(forModel: "ollama/llama3", keys: keys,
                                                                   services: services(models: .failure(down)))
        XCTAssertEqual(unavailable, "Couldn't reach Ollama.", "a failed list is a problem, never a throw")

        // An error of no known kind: Glide's own words, never what it carries (a raw address, server text).
        let raw = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "http://raw.example/secret?q=1"])
        let unknown = try await settings.modelReadinessProblem(forModel: "ollama/llama3", keys: keys,
                                                               services: services(models: .failure(raw)))
        XCTAssertEqual(unknown, L10n.format("provider.local.not_checked", ModelPreset.ollama.localizedTitle))
        XCTAssertFalse(unknown?.contains("raw.example") ?? true)
        XCTAssertTrue(claudeCalls.value.isEmpty && codexCalls.value == 0 && openCodeCalls.value == 0)
        assertUntouched()
    }

    func testLocalServerAnswerForAnotherAddressOrKeyNeverStands() async throws {
        XCTAssertTrue(settings.setBaseURL("http://192.168.1.4:1234/v1", for: .lmstudio))
        XCTAssertEqual(keys.save("sk-lm-synthetic", for: "lmstudio", address: settings.keyAddress(for: .lmstudio)), .done)

        // The optional key goes with the list, to its own server.
        let ready = try await settings.modelReadinessProblem(forModel: "lmstudio/qwen3-8b", keys: keys,
                                                            services: services(models: .success(["qwen3-8b"])))
        XCTAssertNil(ready)
        XCTAssertEqual(listCalls.value.last?.apiKey, "sk-lm-synthetic")
        XCTAssertEqual(listCalls.value.last.map { "\($0.baseURL.host ?? ""):\($0.baseURL.port ?? 0)" }, "192.168.1.4:1234")
        // As 06 allows it: plain http with a key only on the local network, so the real list would be asked.
        XCTAssertNil(listCalls.value.last?.endpointValidationError())

        // The address changes while the list is asked for.
        var gate = ReadinessGate()
        var check = Task { @MainActor [settings, keys] in
            try await settings!.modelReadinessProblem(forModel: "lmstudio/qwen3-8b", keys: keys!,
                                                      services: self.services(models: .success(["qwen3-8b"]), gate: gate))
        }
        await entered(gate)
        XCTAssertTrue(settings.setBaseURL("http://192.168.1.5:1234/v1", for: .lmstudio))
        await gate.open()
        var result = try await check.value
        XCTAssertEqual(result, changedElsewhere, "a list of the earlier server says nothing of this one")

        // The key is replaced while the list is asked for.
        XCTAssertTrue(settings.setBaseURL("http://192.168.1.4:1234/v1", for: .lmstudio))
        gate = ReadinessGate()
        check = Task { @MainActor [settings, keys] in
            try await settings!.modelReadinessProblem(forModel: "lmstudio/qwen3-8b", keys: keys!,
                                                      services: self.services(models: .success(["qwen3-8b"]), gate: gate))
        }
        await entered(gate)
        XCTAssertEqual(keys.save("sk-lm-other", for: "lmstudio", address: settings.keyAddress(for: .lmstudio)), .done)
        await gate.open()
        result = try await check.value
        XCTAssertEqual(result, changedElsewhere)

        // A key saved for another address stops it before anything is asked.
        listCalls.value = []
        XCTAssertTrue(settings.setBaseURL("http://192.168.1.6:1234/v1", for: .lmstudio))
        let refused = try await settings.modelReadinessProblem(forModel: "lmstudio/qwen3-8b", keys: keys,
                                                               services: services(models: .success(["qwen3-8b"])))
        XCTAssertNotNil(refused)
        XCTAssertTrue(listCalls.value.isEmpty, "no key and no list go to the new server")
        assertUntouched()
    }

    func testANewerEditOfTheProvidersConfigurationWhileWaitingIsNeverCoveredByTheAnswer() async throws {
        // The model remembered for the provider changes in Settings while its list is asked for.
        var gate = ReadinessGate()
        var check = Task { @MainActor [settings, keys] in
            try await settings!.modelReadinessProblem(forModel: "ollama/llama3", keys: keys!,
                                                      services: self.services(models: .success(["llama3:latest"]), gate: gate))
        }
        await entered(gate)
        settings.setRememberedModel("qwen3:8b", for: "ollama")
        await gate.open()
        var result = try await check.value
        XCTAssertEqual(result, changedElsewhere)
        XCTAssertEqual(settings.providerModels["ollama"], "qwen3:8b", "the newer edit stays")

        // The model remembered for Codex changes while its account is checked.
        settings.setRememberedModel("gpt-6.3-astra", for: "codex")
        gate = ReadinessGate()
        check = Task { @MainActor [settings, keys] in
            try await settings!.modelReadinessProblem(forModel: "codex/gpt-6.3-astra", keys: keys!,
                                                      services: self.services(gate: gate))
        }
        await entered(gate)
        settings.setRememberedModel("gpt-6.2-sol", for: "codex")
        await gate.open()
        result = try await check.value
        XCTAssertEqual(result, changedElsewhere)
        XCTAssertEqual(settings.providerModels["codex"], "gpt-6.2-sol")
        XCTAssertEqual(settings.model, "sonnet")
    }

    // MARK: API providers

    func testAnAPIProviderNeedsNoExtraCheckAndAMissingKeyAsksNothing() async throws {
        let unready = try await settings.modelReadinessProblem(forModel: "openai/gpt-5.4-mini", keys: keys,
                                                              services: services())
        XCTAssertEqual(unready, settings.setupProblem(forModel: "openai/gpt-5.4-mini", keys: keys))
        XCTAssertNotNil(unready)

        XCTAssertEqual(keys.save("sk-synthetic", for: "openai", address: settings.keyAddress(for: .openai)), .done)
        let ready = try await settings.modelReadinessProblem(forModel: "openai/gpt-5.4-mini", keys: keys,
                                                            services: services())
        XCTAssertNil(ready)
        XCTAssertTrue(askedNothing, "no paid test, no list, no CLI")

        let none = try await settings.modelReadinessProblem(forModel: "  ", keys: keys, services: services())
        XCTAssertEqual(none, L10n.tr("app.hint.choose_ai"))
        XCTAssertTrue(askedNothing)
        assertUntouched()
    }

    // MARK: Quick menu

    func testACodexRememberedFrom051OffersNothingToPickUntilConfirmedAndIsLabelledOnce() {
        let suite = "app.glide.tests.readiness.legacy.\(UUID().uuidString)"
        let legacy = InMemoryDefaults(suiteName: suite)!
        defer { legacy.removePersistentDomain(forName: suite) }
        legacy.set(["codex": "gpt-6.2-sol"], forKey: "providerModels")
        let old = AppSettings(defaults: legacy, preferredLanguages: ["en-US"])
        old.persistMigratedAIActivationIfNeeded()
        let usedEarlier = "\(ModelPreset.codex.localizedTitle) · \(L10n.tr("provider.status.used_unchecked"))"

        for status in [nil, .unavailable, .signedOut] as [CodexAccountStatus?] {
            let section = old.modelMenuSections(keys: keys, codexInstalled: false, codexStatus: { status })
                .first { $0.id == "codex" }
            XCTAssertEqual(section?.evidence, .previouslyUsed, "\(String(describing: status))")
            XCTAssertEqual(section?.title, usedEarlier, "one unchecked label: \(String(describing: status))")
            XCTAssertEqual(section?.choices, [], "\(String(describing: status))")
            XCTAssertEqual(section?.offersCodexAccountCheck, true)
        }
        let confirmed = old.modelMenuSections(keys: keys, codexInstalled: false, codexStatus: { .chatGPT })
            .first { $0.id == "codex" }
        XCTAssertTrue(confirmed?.choices.contains { $0.id == "codex/gpt-6.2-sol" } ?? false)
        XCTAssertEqual(old.providerModels["codex"], "gpt-6.2-sol", "the menu changes no remembered model")
        XCTAssertFalse(old.isAIActivated)
    }

    // MARK: Cancellation and refusal

    func testACancelWhileWaitingThrowsAndARefusalOrNoClickChangesNothing() async throws {
        // Nothing runs until a check is asked for.
        _ = services()
        XCTAssertTrue(askedNothing)

        let gate = ReadinessGate()
        let check = Task { @MainActor [settings, keys] in
            try await settings!.modelReadinessProblem(forModel: "codex/gpt-6.3-astra", keys: keys!,
                                                      services: self.services(gate: gate))
        }
        await entered(gate)
        check.cancel()
        await gate.open()
        do {
            _ = try await check.value
            XCTFail("a cancelled check answers nothing")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        // A check cancelled before it starts asks nothing.
        codexCalls.value = 0
        let early = Task { @MainActor [settings, keys] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await settings!.modelReadinessProblem(forModel: "codex/gpt-6.3-astra", keys: keys!,
                                                             services: self.services())
        }
        do {
            _ = try await early.value
            XCTFail("a cancelled check answers nothing")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(codexCalls.value, 0)

        // A refusal leaves the model in use and every setting as it was.
        let refused = try await settings.modelReadinessProblem(forModel: "codex/gpt-6.3-astra", keys: keys,
                                                               services: services(codex: .signedOut))
        XCTAssertNotNil(refused)
        assertUntouched()
        XCTAssertNil(settings.providerModels["codex"], "nothing remembered for the refused provider")
    }
}
