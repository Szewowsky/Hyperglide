#if DEBUG
import AppKit
import Combine
import CoreGraphics
import Foundation
import GlideCore
import SwiftUI

/// Pure in-memory `UserDefaults` for `--limit-demo`: never touches `cfprefsd`, disk preferences or real settings.
final class LimitDemoMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var registered: [String: Any] = [:]
    private(set) var writeCount = 0

    convenience init() {
        self.init(suiteName: nil)!
    }

    override init?(suiteName: String?) {
        // Nil suite prevents backing by a real domain; every read/write method is overridden below.
        super.init(suiteName: nil)
    }

    var snapshot: [String: Any] {
        lock.withLock { values }
    }

    override func object(forKey key: String) -> Any? {
        lock.withLock { values[key] ?? registered[key] }
    }

    override func set(_ value: Any?, forKey key: String) {
        let saved = value.map { Self.roundTrip($0, forKey: key) }
        lock.withLock {
            writeCount += 1
            values[key] = saved
        }
    }

    override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Float, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any?, forKey: key) }

    override func set(_ url: URL?, forKey key: String) {
        guard let url else { return removeObject(forKey: key) }
        if url.isFileURL {
            set((url.path as NSString).abbreviatingWithTildeInPath as Any?, forKey: key)
        } else {
            set(try? NSKeyedArchiver.archivedData(withRootObject: url as NSURL, requiringSecureCoding: true) as Any?, forKey: key)
        }
    }

    override func setValue(_ value: Any?, forKey key: String) { set(value, forKey: key) }
    override func value(forKey key: String) -> Any? { object(forKey: key) }
    override func removeObject(forKey key: String) { set(nil as Any?, forKey: key) }

    override func string(forKey key: String) -> String? {
        let value = object(forKey: key)
        return value as? String ?? (value as? NSNumber)?.stringValue
    }

    override func bool(forKey key: String) -> Bool {
        let value = object(forKey: key)
        if let text = value as? String { return ["yes", "true", "1"].contains(text.lowercased()) }
        return (value as? NSNumber)?.boolValue ?? false
    }

    override func integer(forKey key: String) -> Int {
        let value = object(forKey: key)
        if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespaces)) ?? 0 }
        return (value as? NSNumber)?.intValue ?? 0
    }

    override func double(forKey key: String) -> Double {
        let value = object(forKey: key)
        return (value as? NSString)?.doubleValue ?? (value as? NSNumber)?.doubleValue ?? 0
    }

    override func float(forKey key: String) -> Float {
        let value = object(forKey: key)
        return (value as? NSString)?.floatValue ?? (value as? NSNumber)?.floatValue ?? 0
    }

    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }

    override func url(forKey key: String) -> URL? {
        let value = object(forKey: key)
        if let path = value as? String { return URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
        return (value as? Data).flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURL.self, from: $0) } as URL?
    }

    override func register(defaults: [String: Any]) {
        let saved = defaults.reduce(into: [String: Any]()) { $0[$1.key] = Self.roundTrip($1.value, forKey: $1.key) }
        lock.withLock { registered.merge(saved) { $1 } }
    }

    override func dictionaryRepresentation() -> [String: Any] {
        lock.withLock { registered.merging(values) { $1 } }
    }

    override func persistentDomain(forName name: String) -> [String: Any]? { nil }
    override func setPersistentDomain(_ domain: [String: Any], forName name: String) {}
    override func removePersistentDomain(forName name: String) {}
    override func synchronize() -> Bool { true }
    override func addSuite(named name: String) { preconditionFailure("LimitDemoMemoryDefaults must never add a real suite") }
    override func removeSuite(named name: String) { preconditionFailure("LimitDemoMemoryDefaults must never remove a real suite") }

    private static func roundTrip(_ value: Any, forKey key: String) -> Any {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: [value], format: .binary, options: 0),
              let copy = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [Any],
              let first = copy.first else {
            preconditionFailure("LimitDemoMemoryDefaults cannot store value for \(key)")
        }
        return first
    }
}

/// Inert in-memory Keychain backend for `--limit-demo`: records call counts so tests prove zero Keychain access.
final class LimitDemoMemoryKeychain: APIKeyStorage {
    private let lock = NSLock()
    private var _calls = 0

    var callCount: Int {
        lock.withLock { _calls }
    }

    func readValue(account: String) -> KeychainStore.ReadResult {
        lock.withLock { _calls += 1 }
        return .notFound
    }

    func lookUp(account: String) -> KeychainStore.Presence {
        lock.withLock { _calls += 1 }
        return .absent
    }

    func save(_ value: String, binding: KeyBinding, account: String) -> Bool {
        lock.withLock { _calls += 1 }
        return false
    }

    func bind(_ binding: KeyBinding, account: String) -> Bool {
        lock.withLock { _calls += 1 }
        return false
    }

    func delete(account: String) -> Bool {
        lock.withLock { _calls += 1 }
        return false
    }
}

/// Movable clock shared by `AgentController`, `AgentHandoverStore`, `CommandPanelController` and the demo UI.
final class LimitDemoClock: @unchecked Sendable {
    static let defaultStartDate: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 10, minute: 0))
            ?? Date(timeIntervalSince1970: 1_798_189_200)
    }()

    /// One hour plus the 1-minute return buffer so advancing moves cleanly past `resetsAt + 60 s`.
    static let advanceStepSeconds: TimeInterval = 3660

    private let lock = NSLock()
    private var current: Date

    init(start: Date = LimitDemoClock.defaultStartDate) {
        current = start
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval = LimitDemoClock.advanceStepSeconds) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }

    func reset(to date: Date = LimitDemoClock.defaultStartDate) {
        lock.withLock { current = date }
    }
}

/// Fake perception returning a deterministic synthetic screen without Accessibility or ScreenCaptureKit.
@MainActor
final class LimitDemoPerception: Perceiving {
    private(set) var observeCount = 0
    var windowTitle = "Quarterly Notes (Demo)"

    func observe(includeScreenshot: Bool) async -> ScreenObservation {
        observeCount += 1
        let elements: [UIElementInfo] = [
            UIElementInfo(id: 1, role: "AXButton", label: "Export", frame: CGRect(x: 40, y: 80, width: 120, height: 32)),
            UIElementInfo(id: 2, role: "AXTextField", label: "Title", frame: CGRect(x: 40, y: 130, width: 320, height: 28)),
            UIElementInfo(id: 3, role: "AXButton", label: "Send", frame: CGRect(x: 40, y: 180, width: 120, height: 32))
        ]
        return ScreenObservation(
            appName: "DemoNotes",
            pid: 0,
            windowTitle: "\(windowTitle) #\(observeCount)",
            canvas: .unknown,
            elements: elements,
            screenshotJPEG: nil,
            accessibilityAvailable: true,
            screenRecordingAvailable: false
        )
    }
}

/// No-op executor that never clicks, types or interacts with macOS, while maintaining a real `ActionStepLog`.
@MainActor
final class LimitDemoExecutor: ActionExecuting {
    func modelHandedOver() {}
    weak var delegate: ActionExecutorDelegate?
    var isPaused = false
    var isFrozen = false
    var stepLog = ActionStepLog()
    var stepDelay: Duration
    /// When true, the next click on "Send" is recorded with `.unknown` outcome and `.send` critical class.
    var failNextSendAsUnknown = false

    private var queue: [Action] = []
    private(set) var performed: [Action] = []
    private(set) var freezeCount = 0
    private(set) var unfreezeCount = 0
    private(set) var feedbackQueue: [String] = []
    private var cancelled = false

    init(stepDelay: Duration = .zero) {
        self.stepDelay = stepDelay
    }

    var isIdle: Bool { queue.isEmpty }

    func enqueue(_ action: Action) {
        guard !isFrozen else { return }
        queue.append(action)
    }

    func enqueueInstant(_ action: Action) {
        enqueue(action)
    }

    func drain() async {
        cancelled = false
        while !queue.isEmpty, !cancelled {
            let action = queue.removeFirst()
            if stepDelay > .zero {
                try? await Task.sleep(for: stepDelay)
                if cancelled { return }
            }
            performed.append(action)
            switch action {
            case let .say(text):
                delegate?.executorWillPerform(action, description: text)
                delegate?.executorDidSay(text)
            case let .open(target):
                delegate?.executorWillPerform(action, description: "open \(target)")
                record(ActionStepRecord(kind: .open, target: target, outcome: .succeeded))
            case .type:
                // Redact typed text just like the real executor: keep only the field name.
                delegate?.executorWillPerform(action, description: "typed into field \"Title\"")
                record(ActionStepRecord(kind: .type, target: "Title", targetIsField: true, outcome: .succeeded))
            case .click:
                if failNextSendAsUnknown {
                    failNextSendAsUnknown = false
                    delegate?.executorWillPerform(action, description: "Send (unknown outcome)")
                    record(ActionStepRecord(kind: .click, target: "Send", outcome: .unknown, consentOperation: .send))
                } else {
                    delegate?.executorWillPerform(action, description: "Export")
                    record(ActionStepRecord(kind: .click, target: "Export", outcome: .succeeded))
                }
            default:
                delegate?.executorWillPerform(action, description: action.shortDescription)
                record(ActionStepRecord(kind: .click, target: "Item", outcome: .succeeded))
            }
        }
    }

    func cancelAll() {
        cancelled = true
        queue.removeAll()
    }

    func takeFeedback() -> [String] {
        defer { feedbackQueue.removeAll() }
        return feedbackQueue
    }

    func taskEnded() {
        cancelled = true
        queue.removeAll()
        isFrozen = false
        stepLog.reset()
        feedbackQueue.removeAll()
    }

    func freeze() async {
        freezeCount += 1
        isFrozen = true
        queue.removeAll()
    }

    func unfreeze() {
        unfreezeCount += 1
        isFrozen = false
    }

    func resetStepLog() {
        stepLog.reset()
    }

    private func record(_ entry: ActionStepRecord) {
        stepLog.record(entry)
        delegate?.executorDidRecordStep(entry)
    }
}

/// Scripted dual-model session router standing in for Claude Code and Codex with zero network or subprocess calls.
@MainActor
final class LimitDemoSessionRouter: ClaudeSessioning {
    var eventHandler: ((ClaudeEvent) -> Void)?
    var terminationHandler: ((String?) -> Void)?
    var isRunning = false

    private let isCodexActive: @MainActor () -> Bool
    private let clock: LimitDemoClock
    private let executor: LimitDemoExecutor
    private let stepDelay: Duration

    /// Controls what the fake Claude session does on its next task.
    var triggerLimitOnNextTask = true
    var armUnknownSendBeforeLimit = false
    var claudeReturnsAfterReset = false

    private(set) var claudeSentTexts: [String] = []
    private(set) var codexSentTexts: [String] = []
    private(set) var restarts = 0
    private(set) var shutdowns = 0
    private var claudeTurnInTask = 0
    private var activeTask: Task<Void, Never>?
    private var runID = 0

    init(isCodexActive: @escaping @MainActor () -> Bool,
         clock: LimitDemoClock,
         executor: LimitDemoExecutor,
         stepDelay: Duration = .zero) {
        self.isCodexActive = isCodexActive
        self.clock = clock
        self.executor = executor
        self.stepDelay = stepDelay
    }

    func resetTaskCounter() {
        claudeTurnInTask = 0
    }

    func start() throws {
        isRunning = true
    }

    func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
        isRunning = true
        activeTask?.cancel()
        runID += 1
        let thisRun = runID
        let codex = isCodexActive()
        if codex {
            codexSentTexts.append(text)
            activeTask = Task { @MainActor [weak self] in
                await self?.emitCodexReply(runID: thisRun)
            }
        } else {
            claudeSentTexts.append(text)
            claudeTurnInTask += 1
            let turn = claudeTurnInTask
            let shouldLimit = triggerLimitOnNextTask && !claudeReturnsAfterReset
            let armUnknown = armUnknownSendBeforeLimit
            activeTask = Task { @MainActor [weak self] in
                await self?.emitClaudeReply(runID: thisRun, turn: turn, shouldLimit: shouldLimit, armUnknown: armUnknown)
            }
        }
    }

    /// Like a real session, an interrupted turn still ends with a result: the controller waits for it.
    func interrupt() {
        let wasRunning = activeTask != nil
        abandon()
        guard wasRunning else { return }
        let epoch = restarts + shutdowns
        Task { @MainActor [weak self] in
            guard let self, self.restarts + self.shutdowns == epoch else { return }
            self.eventHandler?(.result(TurnResult(isError: false, subtype: "interrupted", text: "", terminalReason: "interrupted")))
        }
    }

    private func abandon() {
        runID += 1
        activeTask?.cancel()
        activeTask = nil
    }

    func restart(config: ClaudeLaunchConfig?) throws {
        abandon()
        restarts += 1
        claudeTurnInTask = 0
        isRunning = true
    }

    func shutdown() {
        abandon()
        shutdowns += 1
        claudeTurnInTask = 0
        isRunning = false
    }

    private func emitClaudeReply(runID: Int, turn: Int, shouldLimit: Bool, armUnknown: Bool) async {
        if stepDelay > .zero {
            try? await Task.sleep(for: stepDelay)
            guard self.runID == runID, !Task.isCancelled else { return }
        }
        if !shouldLimit {
            let reply = "say \"\(L10n.tr("limit_demo.reply.claude_done"))\"\ndone\n"
            emitStream(reply, result: TurnResult(isError: false, subtype: "success", text: "", durationMs: 25))
            claudeTurnInTask = 0
            return
        }
        if turn == 1 {
            if armUnknown {
                executor.failNextSendAsUnknown = true
                let reply = "say \"\(L10n.tr("limit_demo.reply.claude_sending"))\"\nopen \"DemoNotes\"\nclick #3\n"
                emitStream(reply, result: TurnResult(isError: false, subtype: "success", text: "", durationMs: 40))
            } else {
                let reply = "say \"\(L10n.tr("limit_demo.reply.claude_checking"))\"\nopen \"DemoNotes\"\ntype \"secret demo draft text\"\n"
                emitStream(reply, result: TurnResult(isError: false, subtype: "success", text: "", durationMs: 40))
            }
            return
        }
        // Turn 2: report a simulated plan limit expiring in 1 hour on the demo clock.
        claudeTurnInTask = 0
        activeTask = nil
        armUnknownSendBeforeLimit = false
        let resetsAt = clock.now().addingTimeInterval(3600)
        eventHandler?(.result(TurnResult(
            isError: true,
            subtype: "error_during_execution",
            text: L10n.tr("limit_demo.reply.claude_limit"),
            errorKind: .planLimit(resetsAt: resetsAt)
        )))
    }

    private func emitCodexReply(runID: Int) async {
        if stepDelay > .zero {
            try? await Task.sleep(for: stepDelay)
            guard self.runID == runID, !Task.isCancelled else { return }
        }
        let reply = "say \"\(L10n.tr("limit_demo.reply.codex_done"))\"\ndone\n"
        emitStream(reply, result: TurnResult(isError: false, subtype: "success", text: "", durationMs: 30))
    }

    private func emitStream(_ text: String, result: TurnResult) {
        activeTask = nil
        eventHandler?(.messageStart)
        eventHandler?(.textDelta(text))
        eventHandler?(.messageStop)
        eventHandler?(.assistant(text: text, synthetic: false))
        eventHandler?(.result(result))
    }
}

/// Bridges `AgentController` to the real `CommandPanelController` without audio, speech or app-wide singletons.
@MainActor
final class LimitDemoUI: AgentUI {
    let panel: CommandPanelController
    private(set) var lastError: String?
    private(set) var lastNotice: HandoverNotice?
    private(set) var offersShown: [HandoverOffer] = []
    private(set) var substitutions: [HandoverSubstitution?] = []
    var onStateChanged: (() -> Void)?

    init(panel: CommandPanelController) {
        self.panel = panel
    }

    func agentPhaseChanged(_ phase: AgentPhase) {
        panel.agentPhaseChanged(phase)
        onStateChanged?()
    }

    func agentActivity(_ text: String?) { panel.agentActivity(text) }
    func agentSaying(_ text: String?) { panel.agentSaying(text) }
    func agentSaid(_ text: String) { panel.agentSaid(text) }

    func agentError(_ text: String) {
        lastError = text
        panel.agentError(text)
        onStateChanged?()
    }

    func agentConfirm(_ question: String) async -> Bool { await panel.agentConfirm(question) }
    func agentConfirm(_ question: String, answer: ConsentAnswer) async -> Bool { await panel.agentConfirm(question, answer: answer) }
    func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
        await panel.agentConfirm(question, answer: answer, prompt: prompt, source: .app)
    }
    func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool {
        await panel.agentConfirm(question, answer: answer, prompt: prompt, source: source)
    }

    func agentMetrics(_ metrics: TurnMetrics) { panel.agentMetrics(metrics) }
    func agentTaskStarted(_ instruction: String) { panel.agentTaskStarted(instruction) }
    func agentNeedsAISetup(for instruction: String) { panel.instructionNotSent(instruction) }
    func agentMissingPermission(_ requirement: PermissionRequirement, instruction: String?) {
        if let instruction { panel.instructionNotSent(instruction) }
    }
    func agentConnectionChanged(unsent: String?) { panel.connectionChanged(unsent: unsent) }
    func agentInstructionNotSent(_ instruction: String) { panel.instructionNotSent(instruction) }

    func agentAskHandover(_ offer: HandoverOffer) async -> HandoverChoice {
        offersShown.append(offer)
        onStateChanged?()
        return await panel.agentAskHandover(offer)
    }

    func agentHandoverReadinessChanged(_ state: HandoverReadinessState) {
        panel.agentHandoverReadinessChanged(state)
        onStateChanged?()
    }

    func agentHandoverStatus(_ notice: HandoverNotice) {
        lastNotice = notice
        panel.agentHandoverStatus(notice)
        onStateChanged?()
    }

    func agentHandoverSubstitutionChanged(_ substitution: HandoverSubstitution?) {
        substitutions.append(substitution)
        panel.agentHandoverSubstitutionChanged(substitution)
        onStateChanged?()
    }

    func agentDismissConfirmation() {
        panel.agentDismissConfirmation()
    }
}

/// Panel delegate that routes bar actions inside the demo without opening real Settings, voice or Keychain.
@MainActor
private final class LimitDemoPanelDelegate: PanelDelegate {
    weak var controller: LimitDemoController?

    func panelSubmitted(_ text: String) { controller?.submitCustomInstruction(text) }
    func panelRequestedStop() { controller?.stopTask() }
    func panelToggledVoice() { controller?.showDemoNotice(L10n.tr("limit_demo.notice.voice_disabled")) }
    func panelCancelledVoice() {}
    func panelRequestedNewConversation() { controller?.resetDemo() }
    func panelRequestedSettings() { controller?.showDemoNotice(L10n.tr("limit_demo.notice.settings_disabled")) }
    func panelRequestedAISetup(target: SettingsAITarget) { controller?.showDemoNotice(L10n.tr("limit_demo.notice.settings_disabled")) }
    func panelSelectedModel(_ modelID: String) { controller?.showDemoNotice(L10n.tr("limit_demo.notice.model_fixed")) }
}

/// Owns the isolated `--limit-demo` stack. Both the demo window buttons and unit tests drive the exact same methods.
@MainActor
final class LimitDemoController: ObservableObject {
    let defaults: LimitDemoMemoryDefaults
    let keychain: LimitDemoMemoryKeychain
    let keys: APIKeyStore
    let settings: AppSettings
    let studioMode: GlideStudioMode
    let codexAccounts: CodexAccountTracker
    let voiceModel: VoiceModelStore
    let recents: RecentModelPairs
    let clock: LimitDemoClock
    let perception: LimitDemoPerception
    let executor: LimitDemoExecutor
    let session: LimitDemoSessionRouter
    let panel: CommandPanelController
    let orb: OrbController
    let ui: LimitDemoUI
    let agent: AgentController
    private let panelDelegate = LimitDemoPanelDelegate()
    private let readinessDelay: Duration
    private let offscreen: Bool
    private var successorShouldFailReadiness = false
    private var taskCounter = 0

    @Published private(set) var clockText = ""
    @Published private(set) var activeModelText = ""
    @Published private(set) var modeText = ""
    @Published private(set) var countsText = ""
    @Published private(set) var limitText = ""
    @Published private(set) var lastDemoNotice = ""
    @Published var autoModeEnabled = false
    @Published var selectedLanguage: InterfaceLanguage

    init(offscreen: Bool = false,
         language: InterfaceLanguage = .polish,
         stepDelay: Duration = .milliseconds(450),
         readinessDelay: Duration = .seconds(2)) {
        self.offscreen = offscreen
        self.readinessDelay = readinessDelay
        self.selectedLanguage = language

        defaults = LimitDemoMemoryDefaults()
        keychain = LimitDemoMemoryKeychain()
        let preferred = language == .polish ? ["pl-PL"] : ["en-US"]
        settings = AppSettings(defaults: defaults, preferredLanguages: preferred)
        settings.interfaceLanguage = language
        settings.cliInstallCheck = { _ in false }
        settings.instantCommands = false
        settings.hybridBar = true
        settings.appearance.showsOrb = true
        settings.activateAI(model: "sonnet")
        settings.markProviderSaved("codex")
        settings.setRememberedModel("gpt-6.3-astra", for: "codex")
        settings.setHandoverSuccessor("codex", for: .claude)

        let capturedSettings = settings
        keys = APIKeyStore(storage: keychain, allowsEnvironment: false, environment: { [:] },
                           address: { [weak capturedSettings] in capturedSettings?.keyAddress(for: $0) })
        keys.usesKeychain = false

        studioMode = GlideStudioMode(defaults: defaults)
        codexAccounts = CodexAccountTracker()
        voiceModel = VoiceModelStore(
            selection: .parakeetV3,
            root: URL(fileURLWithPath: "/nonexistent/hyperglide-demo"),
            isDownloaded: { _, _ in false },
            observeMemoryPressure: false
        )
        recents = RecentModelPairs(defaults: defaults)
        clock = LimitDemoClock()

        panel = CommandPanelController(
            settings: settings,
            offscreen: offscreen,
            voiceModel: voiceModel,
            keys: keys,
            studioMode: studioMode,
            codexAccounts: codexAccounts,
            defaults: defaults
        )
        panel.nowDate = { [clock] in clock.now() }
        panel.setModel(settings.barModelID)

        orb = OrbController(
            bar: panel,
            settings: settings,
            defaults: defaults,
            offscreen: offscreen,
            recents: recents,
            studioMode: studioMode,
            toggleBar: { [weak panel] in panel?.toggle() },
            openAppearance: {}
        )

        perception = LimitDemoPerception()
        executor = LimitDemoExecutor(stepDelay: stepDelay)
        session = LimitDemoSessionRouter(
            isCodexActive: { [weak capturedSettings] in capturedSettings?.effectiveAgentAPIPreset != nil },
            clock: clock,
            executor: executor,
            stepDelay: stepDelay
        )
        ui = LimitDemoUI(panel: panel)

        agent = AgentController(
            session: session,
            perception: perception,
            executor: executor,
            ui: ui,
            settings: { [weak capturedSettings, weak keys, weak codexAccounts] in
                guard let capturedSettings, let keys, let codexAccounts else { return AgentSettings() }
                return capturedSettings.agentSettings(keys: keys, codexAccounts: codexAccounts)
            }
        )
        // Assign the movable clock once so `AgentHandoverStore` keeps its in-memory state across clock advances.
        agent.now = { [clock] in clock.now() }
        agent.mayStartAI = { _ in true }
        agent.frontmostIsSelf = { true }
        agent.handoverPolicy = { [weak capturedSettings] limited in
            capturedSettings?.handoverPolicy(for: limited) ?? .none
        }
        agent.handoverConfiguredModelID = { [weak capturedSettings] in capturedSettings?.model }
        agent.onHandoverModelOverrideChanged = { [weak capturedSettings] override in
            capturedSettings?.setActiveAgentModelOverride(override)
        }
        agent.handoverSuccessorIdentity = { successor in
            // Deterministic synthetic identity for the fake Codex session; never reads real accounts or Keychain.
            guard successor.providerID == "codex" else { return nil }
            return HandoverIdentity(
                modelID: successor.modelID,
                connection: ConnectionIdentity(provider: "codex", accountRevision: 1),
                accountMark: .codex(revision: 1, signedIn: true, uncertain: false)
            )
        }
        agent.handoverCheckReadiness = { [weak self] _ in
            guard let self else { return nil }
            if self.readinessDelay > .zero {
                try await Task.sleep(for: self.readinessDelay)
            }
            return self.successorShouldFailReadiness ? L10n.tr("limit_demo.notice.readiness_failed") : nil
        }
        agent.handoverIsConnectionBusyElsewhere = { _ in false }
        agent.handoverSuccessorAllowsScreenshots = { _ in false }
        agent.handoverPrimaryAccountMark = { provider in
            switch provider {
            case .claude:
                // Never read real Claude account files on disk during the demo.
                return HandoverAccountMark.none
            case .codex:
                return HandoverAccountMark.codex(revision: 1, signedIn: true, uncertain: false)
            }
        }
        agent.handoverIsModelSelectionInProgress = { false }
        settings.onHandoverSettingsChanged = { [weak self] in // As the app does.
            self?.agent.reconcileSubstitutionAfterSettingsChange()
            self?.refreshStatus()
        }
        panel.onSubstitutionExpired = { [weak self] in
            self?.agent.reconcileSubstitutionAfterSettingsChange()
            self?.refreshStatus()
        }
        agent.onPhaseChange = { [weak self] _ in self?.refreshStatus() }
        ui.onStateChanged = { [weak self] in self?.refreshStatus() }

        panelDelegate.controller = self
        panel.delegate = panelDelegate
        agent.noteAutomaticSuccessorIdentities()
        if !offscreen {
            panel.show()
            orb.start()
        }
        refreshStatus()
    }

    // MARK: - Demo scenarios (shared by window buttons and K1 tests)

    func runTaskWithLimit() {
        resetPriorHandoverState()
        successorShouldFailReadiness = false
        session.armUnknownSendBeforeLimit = false
        session.triggerLimitOnNextTask = true
        session.claudeReturnsAfterReset = false
        settings.setHandoverSuccessor("codex", for: .claude)
        agent.noteAutomaticSuccessorIdentities()
        session.resetTaskCounter()
        submitDemoTask(L10n.tr("limit_demo.task.initial"))
    }

    func runNextTask() {
        prepareFreshPanel()
        successorShouldFailReadiness = false
        session.armUnknownSendBeforeLimit = false
        // After the clock moved past reset + 1 min, the limit record expires and Claude completes normally.
        session.claudeReturnsAfterReset = agent.activePlanLimit(for: .claude) == nil
        session.triggerLimitOnNextTask = !session.claudeReturnsAfterReset
        session.resetTaskCounter()
        submitDemoTask(L10n.tr("limit_demo.task.followup"))
    }

    func advanceClockOneHour() {
        clock.advance(by: LimitDemoClock.advanceStepSeconds)
        panel.pruneExpiredSubstitution()
        session.claudeReturnsAfterReset = true
        lastDemoNotice = L10n.format("limit_demo.notice.clock_advanced", formattedTime(clock.now()))
        refreshStatus()
    }

    func runSuccessorNotReady() {
        resetPriorHandoverState()
        successorShouldFailReadiness = true
        session.armUnknownSendBeforeLimit = false
        session.triggerLimitOnNextTask = true
        session.claudeReturnsAfterReset = false
        settings.setHandoverSuccessor("codex", for: .claude)
        if settings.handoverMode == .auto {
            setAutoMode(false)
        }
        submitDemoTask(L10n.tr("limit_demo.task.initial"))
    }

    func runUnknownCriticalSend() {
        resetPriorHandoverState()
        successorShouldFailReadiness = false
        session.armUnknownSendBeforeLimit = true
        session.triggerLimitOnNextTask = true
        session.claudeReturnsAfterReset = false
        settings.setHandoverSuccessor("codex", for: .claude)
        if settings.handoverMode == .auto {
            setAutoMode(false)
        }
        submitDemoTask(L10n.tr("limit_demo.task.send"))
    }

    func runWithoutSuccessor() {
        resetPriorHandoverState()
        successorShouldFailReadiness = false
        session.armUnknownSendBeforeLimit = false
        session.triggerLimitOnNextTask = true
        session.claudeReturnsAfterReset = false
        settings.setHandoverSuccessor("", for: .claude)
        if settings.handoverMode == .auto {
            setAutoMode(false)
        }
        submitDemoTask(L10n.tr("limit_demo.task.initial"))
    }

    func setAutoMode(_ enabled: Bool) {
        if enabled, settings.handoverClaudeSuccessor.isEmpty {
            settings.setHandoverSuccessor("codex", for: .claude)
        }
        settings.handoverMode = enabled ? .auto : .ask
        autoModeEnabled = settings.handoverMode == .auto
        agent.noteAutomaticSuccessorIdentities()
        refreshStatus()
    }

    func setLanguage(_ language: InterfaceLanguage) {
        selectedLanguage = language
        settings.interfaceLanguage = language
        refreshStatus()
    }

    func stopTask() {
        agent.stop()
        refreshStatus()
    }

    func submitCustomInstruction(_ text: String) {
        prepareFreshPanel()
        submitDemoTask(text)
    }

    func resetDemo() {
        resetPriorHandoverState()
        clock.reset()
        successorShouldFailReadiness = false
        session.armUnknownSendBeforeLimit = false
        session.triggerLimitOnNextTask = true
        session.claudeReturnsAfterReset = false
        settings.setHandoverSuccessor("codex", for: .claude)
        settings.handoverMode = .ask
        autoModeEnabled = false
        lastDemoNotice = ""
        refreshStatus()
    }

    func showDemoNotice(_ text: String) {
        lastDemoNotice = text
        panel.agentActivity(text)
        refreshStatus()
    }

    func refreshStatus() {
        clockText = L10n.format("limit_demo.status.clock", formattedTime(clock.now()))
        modeText = L10n.tr(settings.handoverMode == .auto ? "limit_demo.status.mode_auto" : "limit_demo.status.mode_ask")
        activeModelText = L10n.format("limit_demo.status.model", settings.effectiveAgentModel)
        countsText = L10n.format("limit_demo.status.counts",
                                 String(session.claudeSentTexts.count),
                                 String(session.codexSentTexts.count))
        if let limit = agent.activePlanLimit(for: .claude) {
            limitText = L10n.format("limit_demo.status.limit_active", formattedTime(limit.resetsAt))
        } else {
            limitText = L10n.tr("limit_demo.status.limit_none")
        }
        autoModeEnabled = settings.handoverMode == .auto
    }

    private func submitDemoTask(_ instruction: String) {
        taskCounter += 1
        lastDemoNotice = ""
        agent.submit(instruction, source: .typed)
        refreshStatus()
    }

    private func prepareFreshPanel() {
        if !offscreen { panel.show() }
    }

    private func resetPriorHandoverState() {
        agent.stop()
        agent.clearPlanLimit(for: .claude)
        agent.handleManualModelSelection(providerID: "claude")
        session.resetTaskCounter()
        executor.taskEnded()
        panel.pruneExpiredSubstitution()
        prepareFreshPanel()
    }

    private func formattedTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        formatter.timeZone = .current
        return formatter.string(from: date)
    }
}

/// Small control window for `--limit-demo`. Closing it terminates the demo process.
@MainActor
final class LimitDemoWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    var onClose: (() -> Void)?
    private var languageSubscription: AnyCancellable?

    init(controller: LimitDemoController) {
        let view = LimitDemoControlView(controller: controller)
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 220, width: 390, height: 470),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.tr("limit_demo.window_title")
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        super.init()
        window.delegate = self
        languageSubscription = AppLocalization.shared.$revision.sink { [weak window] _ in
            MainActor.assumeIsolated {
                window?.title = L10n.tr("limit_demo.window_title")
            }
        }
    }

    func show() {
        window.title = L10n.tr("limit_demo.window_title")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}

private struct LimitDemoControlView: View {
    @ObservedObject var controller: LimitDemoController
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(l10n.tr("limit_demo.banner"))
                .font(.headline)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.18)))

            VStack(alignment: .leading, spacing: 4) {
                Text(controller.clockText)
                Text(controller.activeModelText)
                Text(controller.modeText)
                Text(controller.limitText)
                Text(controller.countsText)
            }
            .font(.system(.callout, design: .monospaced))
            .foregroundStyle(.secondary)

            Divider()

            VStack(spacing: 8) {
                demoButton("limit_demo.action.task_with_limit") { controller.runTaskWithLimit() }
                demoButton("limit_demo.action.next_task") { controller.runNextTask() }
                demoButton("limit_demo.action.advance_clock") { controller.advanceClockOneHour() }
                demoButton("limit_demo.action.successor_not_ready") { controller.runSuccessorNotReady() }
                demoButton("limit_demo.action.unknown_send") { controller.runUnknownCriticalSend() }
                demoButton("limit_demo.action.no_successor") { controller.runWithoutSuccessor() }
            }

            Toggle(
                l10n.tr("limit_demo.action.auto_mode"),
                isOn: Binding(
                    get: { controller.autoModeEnabled },
                    set: { controller.setAutoMode($0) }
                )
            )

            HStack {
                Button(l10n.tr("limit_demo.action.stop")) { controller.stopTask() }
                Button(l10n.tr("limit_demo.action.reset")) { controller.resetDemo() }
                Spacer()
                Picker(
                    l10n.tr("limit_demo.status.language"),
                    selection: Binding(
                        get: { controller.selectedLanguage },
                        set: { controller.setLanguage($0) }
                    )
                ) {
                    Text("PL").tag(InterfaceLanguage.polish)
                    Text("EN").tag(InterfaceLanguage.english)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 90)
            }

            if !controller.lastDemoNotice.isEmpty {
                Text(controller.lastDemoNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 390)
    }

    private func demoButton(_ key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(l10n.tr(key))
                .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
    }
}

/// Standalone delegate launched by `swift run Glide --limit-demo` (debug builds only).
/// Never initializes `AppDelegate`, `SettingsGuard`, `LegacyDataMigration` or Keychain access.
@MainActor
final class LimitDemoDelegate: NSObject, NSApplicationDelegate {
    private var controller: LimitDemoController?
    private var windowController: LimitDemoWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let menu = NSMenu(), item = NSMenuItem(), submenu = NSMenu() // ⌘Q ends the demo, as closing its window does.
        submenu.addItem(withTitle: L10n.tr("limit_demo.action.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = submenu
        menu.addItem(item)
        NSApp.mainMenu = menu
        let controller = LimitDemoController(
            offscreen: false,
            language: .polish,
            stepDelay: .milliseconds(450),
            readinessDelay: .seconds(2)
        )
        let windowController = LimitDemoWindowController(controller: controller)
        windowController.onClose = {
            NSApp.terminate(nil)
        }
        self.controller = controller
        self.windowController = windowController
        windowController.show()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
#endif
