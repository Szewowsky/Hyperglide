import CoreGraphics
import Foundation
import GlideTestSupport
import XCTest
@testable import Glide
@testable import GlideCore

/// Minimal in-process URLProtocol stub for verifying HTTP requests sent through `ModelSessionRouter` + `APIConnectionPin`.
private final class HandoverStubURLProtocol: URLProtocol {
    struct RecordedRequest: Sendable {
        let method: String
        let url: URL?
        let authHeader: String?
        let body: String
    }

    private static let lock = NSLock()
    private static var _requests: [RecordedRequest] = []
    private static var _responseBody: String = ""

    static func reset(responseBody: String = "") {
        lock.lock()
        defer { lock.unlock() }
        _requests = []
        _responseBody = responseBody
    }

    static var requests: [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HandoverStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let bodyData: Data
        if let httpBody = request.httpBody {
            bodyData = httpBody
        } else if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 { data.append(buffer, count: read) } else { break }
            }
            stream.close()
            bodyData = data
        } else {
            bodyData = Data()
        }

        let recorded = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: request.url,
            authHeader: request.value(forHTTPHeaderField: "Authorization"),
            body: String(data: bodyData, encoding: .utf8) ?? ""
        )
        let responseBody: String = Self.lock.withLock {
            Self._requests.append(recorded)
            return Self._responseBody
        }

        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.example.com")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !responseBody.isEmpty {
            client?.urlProtocol(self, didLoad: Data(responseBody.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Fake Keychain backend for isolated `APIKeyStore` tests (never touches the macOS Keychain).
private final class HandoverMemoryKeychain: APIKeyStorage {
    var items: [String: (value: String, binding: KeyBinding)] = [:]

    func readValue(account: String) -> KeychainStore.ReadResult {
        guard let entry = items[account] else { return .notFound }
        return .found(entry.value, .bound(entry.binding))
    }

    func lookUp(account: String) -> KeychainStore.Presence {
        guard let entry = items[account] else { return .absent }
        return .present(.bound(entry.binding))
    }

    func save(_ value: String, binding: KeyBinding, account: String) -> Bool {
        items[account] = (value, binding)
        return true
    }

    func bind(_ binding: KeyBinding, account: String) -> Bool {
        guard var entry = items[account] else { return false }
        entry.binding = binding
        items[account] = entry
        return true
    }

    func delete(account: String) -> Bool {
        items.removeValue(forKey: account)
        return true
    }
}

/// Stub Codex launcher that never executes the real `codex` binary.
private struct StubCodexLauncher: CodexLauncher {
    func launch() throws -> CodexChannel {
        throw CodexFailure.notInstalled
    }
}

/// Integration tests exercising plan-limit handover through the real `ModelSessionRouter`, `APIConnectionPin`,
/// `HTTPModelSession`, `AppSettings` (single source of truth), `APIKeyStore`, `ModelStartGate.isInUse`,
/// and `ShelfInterpretation` (K5).
@MainActor
final class ModelHandoverIntegrationTests: XCTestCase {

    private final class StubPerception: Perceiving {
        var title = "Initial Window"
        func observe(includeScreenshot: Bool) async -> ScreenObservation {
            let elements = (1...15).map {
                UIElementInfo(id: $0, role: "AXButton", label: "Btn \($0)",
                              frame: CGRect(x: 10, y: CGFloat($0 * 20), width: 60, height: 20))
            }
            return ScreenObservation(appName: "TestApp", pid: 1, windowTitle: title, canvas: .unknown,
                                     elements: elements, screenshotJPEG: nil,
                                     accessibilityAvailable: true, screenRecordingAvailable: false)
        }
    }

    private final class StubExecutor: ActionExecuting {
        func modelHandedOver() {}
        weak var delegate: ActionExecutorDelegate?
        var isPaused = false
        var isFrozen = false
        var stepLog = ActionStepLog()
        func enqueue(_ action: Action) {}
        func drain() async {}
        func cancelAll() {}
        func takeFeedback() -> [String] { [] }
        func freeze() async { isFrozen = true }
        func unfreeze() { isFrozen = false }
        func resetStepLog() { stepLog.reset() }
        func taskEnded() { isFrozen = false; stepLog.reset() }
    }

    private final class StubUI: AgentUI {
        var handoverChoice: HandoverChoice = .thisTaskOnly
        var onAskHandover: ((HandoverOffer) async -> HandoverChoice)?
        private(set) var offers: [HandoverOffer] = []
        private(set) var errors: [String] = []
        private(set) var substitutions: [HandoverSubstitution?] = []
        func agentPhaseChanged(_ phase: AgentPhase) {}
        func agentActivity(_ text: String?) {}
        func agentSaid(_ text: String) {}
        func agentError(_ text: String) { errors.append(text) }
        func agentConfirm(_ question: String) async -> Bool { true }
        func agentMetrics(_ metrics: TurnMetrics) {}
        func agentTaskStarted(_ instruction: String) {}
        func agentAskHandover(_ offer: HandoverOffer) async -> HandoverChoice {
            offers.append(offer)
            if let onAskHandover { return await onAskHandover(offer) }
            return handoverChoice
        }
        func agentHandoverSubstitutionChanged(_ substitution: HandoverSubstitution?) {
            substitutions.append(substitution)
        }
    }

    /// Scriptable Claude session stand-in for testing Claude -> Codex transitions through `ModelSessionRouter`.
    private final class ScriptedClaudeSession: ClaudeSessioning {
        var eventHandler: ((ClaudeEvent) -> Void)?
        var terminationHandler: ((String?) -> Void)?
        private(set) var isRunning = false
        private(set) var sent: [String] = []
        private(set) var shutdownCount = 0

        func start() throws { isRunning = true }
        func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
            isRunning = true
            sent.append(text)
        }
        func interrupt() {}
        func restart(config: ClaudeLaunchConfig?) throws { isRunning = true }
        func shutdown() { isRunning = false; shutdownCount += 1 }
        func push(_ event: ClaudeEvent) { eventHandler?(event) }
    }

    private func openAISSE(text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        data: {"choices":[{"delta":{"content":"\(escaped)"},"finish_reason":null}]}

        data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

        data: [DONE]

        """
    }

    private func makeSettingsAndKeys() -> (AppSettings, APIKeyStore, UserDefaults, String) {
        let suite = "app.hyperglide.handover.test.\(UUID().uuidString)"
        let defaults = InMemoryDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = AppSettings(defaults: defaults)
        let keychain = HandoverMemoryKeychain()
        let keys = APIKeyStore(storage: keychain, allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        return (settings, keys, defaults, suite)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("Timed out waiting for condition"); return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Codex -> API through real ModelSessionRouter + APIConnectionPin + HTTPModelSession

    func testCodexToAPIHandoverRestartsSharedHTTPSessionRepinsAndLeavesSettingsModelUnchanged() async throws {
        let (settings, keys, defaults, suite) = makeSettingsAndKeys()
        defer { defaults.removePersistentDomain(forName: suite) }

        let customURL = URL(string: "https://api.openai.com/v1")!
        XCTAssertEqual(keys.save("sk-test-handover-key-1234", for: ModelPreset.openai.id, address: customURL), .done)
        settings.activateAI(model: "codex/gpt-6.3-astra")
        XCTAssertEqual(settings.model, "codex/gpt-6.3-astra")

        HandoverStubURLProtocol.reset(responseBody: openAISSE(text: "done\n"))
        let stubURLSession = HandoverStubURLProtocol.makeSession()
        let pin = APIConnectionPin()
        let codexAccounts = CodexAccountTracker()
        _ = codexAccounts.confirmed(CodexAccountIdentity(accountRead: ["account": ["email": "a@example.com"]]), refreshed: false)

        var router: ModelSessionRouter!
        var agent: AgentController!

        // Use a scripted session for the first HTTP turn (Codex) by injecting an HTTPModelSession whose
        // Codex turn is simulated via restart, OR run Codex -> API directly on the real HTTPModelSession!
        // Here we test the real HTTPModelSession + APIConnectionPin + ModelSessionRouter end-to-end:
        // start with a scripted Claude -> OpenAI AND a direct Codex -> OpenAI pin/restart verification.
        let httpSession = HTTPModelSession(
            configProvider: {
                try pin.config(settings: settings, keys: keys,
                               isLaunching: router.isLaunchingAPI,
                               isBusy: agent?.phase.isBusy ?? false)
            },
            urlSession: stubURLSession
        )
        httpSession.codexAccounts = codexAccounts

        router = ModelSessionRouter(
            wantsAPI: { settings.effectiveAgentAPIPreset != nil },
            makeClaude: { ScriptedClaudeSession() },
            makeHTTP: { httpSession },
            wantsOpenCode: { settings.effectiveAgentAPIPreset?.backend == .openCode }
        )

        // 1. Launch on Codex through router + pin -> pins Codex on the shared HTTPModelSession.
        try router.start()
        XCTAssertEqual(pin.launched?.presetID, ModelPreset.codex.id)
        XCTAssertEqual(settings.effectiveAgentModel, "codex/gpt-6.3-astra")

        // 2. Handover switches active override to OpenAI without mutating `settings.model`.
        let perception = StubPerception()
        perception.title = "FRESH_HANDOVER_WINDOW"
        let executor = StubExecutor()
        executor.stepLog.record(ActionStepRecord(kind: .open, target: "Notes", outcome: .succeeded))
        let ui = StubUI()
        ui.handoverChoice = .thisTaskOnly

        agent = AgentController(
            session: router,
            perception: perception,
            executor: executor,
            ui: ui,
            settings: { settings.agentSettings(keys: keys, codexAccounts: codexAccounts) }
        )
        let openAISuccessor = HandoverSuccessor(
            providerID: ModelPreset.openai.id,
            modelID: "openai/gpt-5.4",
            providerName: "OpenAI",
            modelDisplayName: "gpt-5.4",
            destinationAddress: customURL.absoluteString
        )
        agent.handoverConfiguredModelID = { settings.model }
        agent.onHandoverModelOverrideChanged = { settings.setActiveAgentModelOverride($0) }
        agent.handoverPolicy = { _ in HandoverPolicy(mode: .ask, successor: openAISuccessor) }
        agent.handoverSuccessorIdentity = { settings.handoverIdentity(for: $0, keys: keys, codexAccounts: codexAccounts) }
        agent.handoverCheckReadiness = { _ in nil }

        // Pre-record a Codex plan limit in memory and submit a task (directly triggers handover to OpenAI).
        let reset = Date().addingTimeInterval(3600)
        agent.handoverStore.recordLimit(for: .codex, rawResetsAt: reset)
        agent.submit("Summarize notes", source: .typed)

        await waitUntil { agent.phase == .idle && !HandoverStubURLProtocol.requests.isEmpty }

        // Verify: OpenAI endpoint received the POST request with the OpenAI key, `pin` switched to OpenAI,
        // and `settings.model` (and UserDefaults!) remained `"codex/gpt-6.3-astra"`.
        let postRequests = HandoverStubURLProtocol.requests.filter { $0.method == "POST" }
        XCTAssertEqual(postRequests.count, 1)
        XCTAssertEqual(postRequests[0].authHeader, "Bearer sk-test-handover-key-1234")
        XCTAssertTrue(postRequests[0].body.contains("Summarize notes"))
        XCTAssertTrue(postRequests[0].body.contains("FRESH_HANDOVER_WINDOW"))
        XCTAssertEqual(pin.launched?.presetID, ModelPreset.openai.id)
        XCTAssertEqual(settings.model, "codex/gpt-6.3-astra", "settings.model must never change")
        XCTAssertEqual(defaults.string(forKey: "model"), "codex/gpt-6.3-astra", "disk defaults must never change")
        XCTAssertNil(settings.activeAgentModelOverride, "thisTaskOnly override clears after task ends")
    }

    // MARK: - Claude -> Codex through real ModelSessionRouter + APIConnectionPin

    func testClaudeToCodexHandoverShutsDownClaudeAndPinsCodexOnRouter() async throws {
        CodexTransport.setLauncherForTesting(StubCodexLauncher())
        defer { CodexTransport.setLauncherForTesting(nil) }

        let (settings, keys, defaults, suite) = makeSettingsAndKeys()
        defer { defaults.removePersistentDomain(forName: suite) }

        settings.activateAI(model: "sonnet")
        let codexAccounts = CodexAccountTracker()
        _ = codexAccounts.confirmed(CodexAccountIdentity(accountRead: ["account": ["email": "c@example.com"]]), refreshed: false)
        let pin = APIConnectionPin()
        let claudeSession = ScriptedClaudeSession()

        var router: ModelSessionRouter!
        var agent: AgentController!
        let httpSession = HTTPModelSession(
            configProvider: {
                try pin.config(settings: settings, keys: keys,
                               isLaunching: router.isLaunchingAPI,
                               isBusy: agent?.phase.isBusy ?? false)
            },
            urlSession: HandoverStubURLProtocol.makeSession()
        )
        httpSession.codexAccounts = codexAccounts

        router = ModelSessionRouter(
            wantsAPI: { settings.effectiveAgentAPIPreset != nil },
            makeClaude: { claudeSession },
            makeHTTP: { httpSession },
            wantsOpenCode: { settings.effectiveAgentAPIPreset?.backend == .openCode }
        )

        let perception = StubPerception()
        let executor = StubExecutor()
        let ui = StubUI()
        ui.handoverChoice = .thisTaskOnly

        agent = AgentController(
            session: router,
            perception: perception,
            executor: executor,
            ui: ui,
            settings: { settings.agentSettings(keys: keys, codexAccounts: codexAccounts) }
        )
        let codexSuccessor = HandoverSuccessor(
            providerID: ModelPreset.codex.id,
            modelID: "codex/gpt-6.3-astra",
            providerName: "Codex",
            modelDisplayName: "GPT-6.3 Astra"
        )
        agent.handoverConfiguredModelID = { settings.model }
        agent.onHandoverModelOverrideChanged = { settings.setActiveAgentModelOverride($0) }
        agent.handoverPolicy = { _ in HandoverPolicy(mode: .ask, successor: codexSuccessor) }
        agent.handoverSuccessorIdentity = { settings.handoverIdentity(for: $0, keys: keys, codexAccounts: codexAccounts) }
        agent.handoverCheckReadiness = { _ in nil }

        agent.submit("Draft a summary for the meeting", source: .typed)
        await waitUntil { claudeSession.sent.count == 1 }
        XCTAssertEqual(settings.effectiveAgentModel, "sonnet")

        // Claude hits its plan limit -> router shuts down Claude and switches to Codex on HTTPModelSession!
        claudeSession.push(.result(TurnResult(
            isError: true,
            subtype: "error_during_execution",
            text: "Claude limit",
            errorKind: .planLimit(resetsAt: Date().addingTimeInterval(3600))
        )))

        await waitUntil { pin.launched?.presetID == ModelPreset.codex.id }
        XCTAssertEqual(claudeSession.shutdownCount, 1, "Claude session shut down when switching to Codex")
        XCTAssertEqual(pin.launched?.presetID, ModelPreset.codex.id)
        XCTAssertEqual(settings.model, "sonnet", "settings.model must remain Claude")
        agent.stop()
    }

    // MARK: - Key / address change before send sends 0 HTTP requests through router + pin

    func testKeyChangeBeforeSendSendsZeroHTTPRequestsThroughRouter() async throws {
        let (settings, keys, defaults, suite) = makeSettingsAndKeys()
        defer { defaults.removePersistentDomain(forName: suite) }

        let url = URL(string: "https://api.openai.com/v1")!
        XCTAssertEqual(keys.save("sk-key-one-1234", for: ModelPreset.openai.id, address: url), .done)
        settings.activateAI(model: "sonnet")

        HandoverStubURLProtocol.reset(responseBody: openAISSE(text: "done\n"))
        let pin = APIConnectionPin()
        let claudeSession = ScriptedClaudeSession()
        var router: ModelSessionRouter!
        var agent: AgentController!
        let httpSession = HTTPModelSession(
            configProvider: {
                try pin.config(settings: settings, keys: keys,
                               isLaunching: router.isLaunchingAPI,
                               isBusy: agent?.phase.isBusy ?? false)
            },
            urlSession: HandoverStubURLProtocol.makeSession()
        )
        router = ModelSessionRouter(
            wantsAPI: { settings.effectiveAgentAPIPreset != nil },
            makeClaude: { claudeSession },
            makeHTTP: { httpSession }
        )

        let perception = StubPerception()
        let executor = StubExecutor()
        let ui = StubUI()
        let openAISuccessor = HandoverSuccessor(
            providerID: ModelPreset.openai.id,
            modelID: "openai/gpt-5.4",
            providerName: "OpenAI",
            modelDisplayName: "gpt-5.4",
            destinationAddress: url.absoluteString
        )
        // Rotate API key right as the user clicks approve on the card!
        ui.onAskHandover = { _ in
            _ = keys.save("sk-key-two-5678", for: ModelPreset.openai.id, address: url)
            return .thisTaskOnly
        }

        agent = AgentController(
            session: router,
            perception: perception,
            executor: executor,
            ui: ui,
            settings: { settings.agentSettings(keys: keys) }
        )
        agent.handoverConfiguredModelID = { settings.model }
        agent.onHandoverModelOverrideChanged = { settings.setActiveAgentModelOverride($0) }
        agent.handoverPolicy = { _ in HandoverPolicy(mode: .ask, successor: openAISuccessor) }
        agent.handoverSuccessorIdentity = { settings.handoverIdentity(for: $0, keys: keys) }
        agent.handoverCheckReadiness = { _ in nil }

        agent.submit("Do work", source: .typed)
        await waitUntil { claudeSession.sent.count == 1 }
        claudeSession.push(.result(TurnResult(
            isError: true,
            subtype: "error_during_execution",
            text: "Claude limit",
            errorKind: .planLimit(resetsAt: Date().addingTimeInterval(3600))
        )))

        await waitUntil { !agent.phase.isBusy }
        XCTAssertTrue(HandoverStubURLProtocol.requests.isEmpty, "0 HTTP requests (not even HEAD warmUp) after key change")
    }

    // MARK: - K5: Shelf interpretation disabled during substitution

    func testK5ShelfInterpretationDisabledDuringSubstitutionAndReEnabledAfter() {
        let (settings, keys, defaults, suite) = makeSettingsAndKeys()
        defer { defaults.removePersistentDomain(forName: suite) }

        let url = URL(string: "https://api.openai.com/v1")!
        XCTAssertEqual(keys.save("sk-shelf-key-1234", for: ModelPreset.openai.id, address: url), .done)
        settings.activateAI(model: "openai/gpt-5.4")
        settings.modelInterpretsCommands = true

        XCTAssertTrue(settings.canInterpretShelfRequests)
        XCTAssertNotNil(settings.shelfInterpretationChannel(keys: keys, urlSession: HandoverStubURLProtocol.makeSession(),
                                                            isReady: { true }))

        // Activate a temporary handover override -> Shelf interpretation MUST be disabled!
        settings.setActiveAgentModelOverride("sonnet")
        XCTAssertFalse(settings.canInterpretShelfRequests, "K5: Shelf interpretation disabled during substitution")
        XCTAssertNil(settings.shelfInterpretationChannel(keys: keys, urlSession: HandoverStubURLProtocol.makeSession(),
                                                         isReady: { true }))

        // Clear override -> re-enabled for the configured model.
        settings.setActiveAgentModelOverride(nil)
        XCTAssertTrue(settings.canInterpretShelfRequests)
    }

    // MARK: - Connections in use during handover

    func testConnectionsInUseGuardsPredecessorAndSuccessorAddressesAndKeys() {
        let (settings, keys, defaults, suite) = makeSettingsAndKeys()
        defer { defaults.removePersistentDomain(forName: suite) }

        let urlA = URL(string: "https://server-a.example/v1")!
        let urlB = URL(string: "https://server-b.example/v1")!
        XCTAssertTrue(settings.setBaseURL(urlA.absoluteString, for: .customOpenAI))
        XCTAssertEqual(keys.save("sk-in-use-key-1234", for: ModelPreset.customOpenAI.id, address: urlA), .done)

        var handoverProviders: Set<String> = [AppSettings.claudeProviderID, ModelPreset.customOpenAI.id]
        let inUse: @MainActor (String) -> Bool = { id in
            ModelStartGate.isInUse(id, agentBusy: true, taskProvider: AppSettings.claudeProviderID,
                                   activeProvider: AppSettings.claudeProviderID, clipHoldsConnection: false,
                                   handoverProviders: handoverProviders)
        }
        settings.isConnectionInUse = inUse
        keys.isInUse = inUse

        // While card is open: both predecessor (claude) and successor (custom-openai) are in use.
        XCTAssertTrue(inUse(AppSettings.claudeProviderID))
        XCTAssertTrue(inUse(ModelPreset.customOpenAI.id))
        XCTAssertFalse(inUse(ModelPreset.deepseek.id))
        XCTAssertFalse(settings.setBaseURL(urlB.absoluteString, for: .customOpenAI),
                       "Successor address cannot change while handover card is open")
        XCTAssertEqual(keys.save("sk-other-key-5678", for: ModelPreset.customOpenAI.id, address: urlA), .inUse,
                       "Successor key cannot change while handover card is open")

        // After handover finishes: connections are released.
        handoverProviders = []
        XCTAssertFalse(ModelStartGate.isInUse(ModelPreset.customOpenAI.id, agentBusy: false, taskProvider: nil,
                                              activeProvider: AppSettings.claudeProviderID, clipHoldsConnection: false,
                                              handoverProviders: handoverProviders))
    }

    func testOrdinaryModelKeepsGlobalScreenshotPolicyWhileSubstituteAppliesModelImagePolicy() {
        let (settings, keys, defaults, suite) = makeSettingsAndKeys()
        defer { defaults.removePersistentDomain(forName: suite) }

        settings.screenshotPolicy = .always
        settings.setImageMode(.never, for: .openai)
        settings.activateAI(model: "openai/gpt-5.4")

        // Ordinary model (no substitution): keeps global `.always` screenshotPolicy unchanged.
        XCTAssertEqual(settings.agentSettings.screenshotPolicy, .always)
        XCTAssertEqual(settings.agentSettings(keys: keys).screenshotPolicy, .always)

        // When OpenAI runs as a handover substitute: respects its `.never` image mode!
        settings.activateAI(model: "sonnet")
        settings.setActiveAgentModelOverride("openai/gpt-5.4")
        XCTAssertEqual(settings.agentSettings.screenshotPolicy, .never)
        XCTAssertEqual(settings.agentSettings(keys: keys).screenshotPolicy, .never)
    }

    // MARK: - Ticket 16 (K2 & K3): Chosen successor model on card, readiness, takeover, and model change during until-reset

    func testTicket16K2AndK3ChosenSuccessorModelUsedOnCardReadinessAndHandoverAndModelSwitchReasksUntilReset() async throws {
        let (settings, keys, defaults, suite) = makeSettingsAndKeys()
        defer { defaults.removePersistentDomain(forName: suite) }

        let openAIURL = URL(string: "https://api.openai.com/v1")!
        XCTAssertEqual(keys.save("sk-ticket16-key-1234", for: ModelPreset.openai.id, address: openAIURL), .done)
        settings.markProviderSaved(ModelPreset.openai.id)
        settings.activateAI(model: "sonnet")

        // Pick a non-default OpenAI model as Claude's successor, then later use a DIFFERENT OpenAI model on the bar.
        settings.setHandoverSuccessorModelSelection("openai/gpt-5.4-nano", for: .claude)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertNil(settings.providerModels[ModelPreset.openai.id])

        settings.activateAI(model: "openai/gpt-6.3-astra")
        settings.activateAI(model: "sonnet")
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.providerModels[ModelPreset.openai.id], "gpt-6.3-astra")

        HandoverStubURLProtocol.reset(responseBody: openAISSE(text: "done\n"))
        let stubURLSession = HandoverStubURLProtocol.makeSession()
        let pin = APIConnectionPin()
        let claudeSession = ScriptedClaudeSession()

        var router: ModelSessionRouter!
        var agent: AgentController!
        let httpSession = HTTPModelSession(
            configProvider: {
                try pin.config(settings: settings, keys: keys,
                               isLaunching: router.isLaunchingAPI,
                               isBusy: agent?.phase.isBusy ?? false)
            },
            urlSession: stubURLSession
        )
        router = ModelSessionRouter(
            wantsAPI: { settings.effectiveAgentAPIPreset != nil },
            makeClaude: { claudeSession },
            makeHTTP: { httpSession },
            wantsOpenCode: { settings.effectiveAgentAPIPreset?.backend == .openCode }
        )

        let perception = StubPerception()
        let executor = StubExecutor()
        let ui = StubUI()
        ui.handoverChoice = .untilReset

        agent = AgentController(
            session: router,
            perception: perception,
            executor: executor,
            ui: ui,
            settings: { settings.agentSettings(keys: keys) }
        )
        var readinessCheckedModelIDs: [String] = []
        agent.handoverConfiguredModelID = { settings.model }
        agent.onHandoverModelOverrideChanged = { settings.setActiveAgentModelOverride($0) }
        agent.handoverPolicy = { settings.handoverPolicy(for: $0) }
        agent.handoverSuccessorIdentity = { settings.handoverIdentity(for: $0, keys: keys) }
        agent.handoverCheckReadiness = { successor in
            readinessCheckedModelIDs.append(successor.modelID)
            return nil
        }
        settings.onHandoverSettingsChanged = {
            agent.reconcileSubstitutionAfterSettingsChange()
        }

        // 1. Trigger Claude limit -> card, readiness, and actual HTTP request must all use `gpt-5.4-nano` (not `gpt-6.3-astra`).
        agent.handoverStore.recordLimit(for: .claude, rawResetsAt: Date().addingTimeInterval(3600))
        agent.submit("Summarize quarterly report", source: .typed)
        await waitUntil { agent.phase == .idle && HandoverStubURLProtocol.requests.filter({ $0.method == "POST" }).count == 1 }

        XCTAssertEqual(ui.offers.count, 1)
        XCTAssertEqual(ui.offers[0].successor.modelID, "openai/gpt-5.4-nano")
        XCTAssertEqual(ui.offers[0].successor.modelDisplayName, "gpt-5.4-nano")
        XCTAssertEqual(readinessCheckedModelIDs, ["openai/gpt-5.4-nano"])
        let firstPost = try XCTUnwrap(HandoverStubURLProtocol.requests.filter { $0.method == "POST" }.first)
        XCTAssertTrue(firstPost.body.contains("\"model\":\"gpt-5.4-nano\""), "Expected gpt-5.4-nano in body: \(firstPost.body)")
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.providerModels[ModelPreset.openai.id], "gpt-6.3-astra")

        // 2. K3: While "use until reset" consent is active for `gpt-5.4-nano`, change ONLY the successor model to `gpt-5.4-mini`.
        // The old consent must not carry over: substitution clears and the next task asks on the card for `gpt-5.4-mini`.
        settings.setHandoverSuccessorModelSelection("openai/gpt-5.4-mini", for: .claude)
        XCTAssertNil(settings.activeAgentModelOverride)

        ui.handoverChoice = .thisTaskOnly
        agent.submit("Draft reply to Alex", source: .typed)
        await waitUntil { agent.phase == .idle && HandoverStubURLProtocol.requests.filter({ $0.method == "POST" }).count == 2 }

        XCTAssertEqual(ui.offers.count, 2, "Next task must ask again for the newly selected model")
        XCTAssertEqual(ui.offers[1].successor.modelID, "openai/gpt-5.4-mini")
        XCTAssertEqual(readinessCheckedModelIDs, ["openai/gpt-5.4-nano", "openai/gpt-5.4-mini"])
        let secondPost = try XCTUnwrap(HandoverStubURLProtocol.requests.filter { $0.method == "POST" }.last)
        XCTAssertTrue(secondPost.body.contains("\"model\":\"gpt-5.4-mini\""), "Expected gpt-5.4-mini in body: \(secondPost.body)")

        // 3. Audit 16, D2: with "Take over automatically", another model chosen while the first one is being checked keeps
        // its own baseline. The running task ends with the first one, and the next goes to the new one without a question.
        settings.handoverMode = .auto
        agent.noteAutomaticSuccessorIdentities()
        settings.onHandoverSettingsChanged = {
            agent.noteAutomaticSuccessorIdentities()
            agent.reconcileSubstitutionAfterSettingsChange()
        }
        agent.handoverCheckReadiness = { successor in
            if successor.modelID == "openai/gpt-5.4-mini" { settings.setHandoverSuccessorModelSelection("openai/gpt-5.4-nano", for: .claude) }
            return nil
        }
        func posts() -> [String] { HandoverStubURLProtocol.requests.filter { $0.method == "POST" }.map(\.body) }
        agent.submit("Third task", source: .typed)
        await waitUntil { agent.phase == .idle && posts().count == 3 }
        XCTAssertTrue(posts().last?.contains("\"model\":\"gpt-5.4-mini\"") == true, posts().last ?? "none")
        agent.submit("Fourth task", source: .typed)
        await waitUntil { agent.phase == .idle && posts().count == 4 }
        XCTAssertEqual(ui.offers.count, 2, "Settings still say Take over automatically")
        XCTAssertTrue(posts().last?.contains("\"model\":\"gpt-5.4-nano\"") == true, posts().last ?? "none")
    }
}
