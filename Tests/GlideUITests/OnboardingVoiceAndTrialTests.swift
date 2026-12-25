import AppKit
import AVFoundation
import Combine
import Speech
import SwiftUI
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// Steps 6 (microphone) and 7 (trial) of the setup: every choice, every denial, the button cooldown,
/// and 3,000 randomly interleaved steps.
@MainActor
final class OnboardingVoiceAndTrialTests: XCTestCase {
    private final class StubPermissions: PermissionsProviding {
        var states: [PermissionKind: PermissionState] = [
            .screenRecording: .denied,
            .accessibility: .denied,
            .microphone: .notDetermined,
            .speechRecognition: .notDetermined,
        ]
        var requestResults: [PermissionKind: PermissionState] = [:]
        var requested: [PermissionKind] = []
        var openedSettings: [PermissionKind] = []

        func state(_ kind: PermissionKind) -> PermissionState { states[kind] ?? .notDetermined }
        func request(_ kind: PermissionKind) async -> PermissionState {
            requested.append(kind)
            if let next = requestResults[kind] {
                states[kind] = next
                return next
            }
            return state(kind)
        }
        func openSystemSettings(_ kind: PermissionKind) {
            openedSettings.append(kind)
        }
    }

    private final class StubLiveEngine: LiveSpeechEngine {
        var onText: ((String) -> Void)?
        var onFailure: ((String) -> Void)?
        var attachedCount = 0
        var endCount = 0
        func attach(_ sink: SpeechAudioSink) { attachedCount += 1 }
        func startNextUtterance() {}
        func end() { endCount += 1 }
    }

    private final class TrackedMicrophone: OpenMicrophone, @unchecked Sendable {
        let onClose: () -> Void
        private let lock = NSLock()
        private var _isRunning = true
        let notificationSource: AnyObject = NSObject()

        init(onClose: @escaping () -> Void = {}) {
            self.onClose = onClose
        }

        var isRunning: Bool { lock.withLock { _isRunning } }

        func close() {
            let shouldCall = lock.withLock { () -> Bool in
                guard _isRunning else { return false }
                _isRunning = false
                return true
            }
            if shouldCall { onClose() }
        }
    }

    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = false
        var value: Bool {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    /// Deterministic PRNG for the 3,000-step interleaving fuzz test.
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func nextInt(upperBound: Int) -> Int {
            Int(next() % UInt64(upperBound))
        }
    }

    /// Captures all open/close microphone calls and injectable local/Apple recognition for `TrialVoiceSession`.
    @MainActor
    private final class TrialVoiceRig {
        var openCount = 0
        var closeCount = 0
        var appleEngineCreationCount = 0
        var activeAppleEngines: [StubLiveEngine] = []
        var pendingLocalDecodes: [(samples: [Float], language: String, resume: (ModelTranscriptOutcome) -> Void)] = []
        var immediateLocalOutcome: ModelTranscriptOutcome? = .text("Pokaż komendy")
        var holdAppleSetup = false
        var pendingAppleSetups: [CheckedContinuation<LiveSpeechEngine, Error>] = []
        var micAllowed = true
        var speechAllowed = true
        var openError: Error?
        var lastRecorder: UtteranceRecorder?

        var currentlyOpenMicrophones: Int { openCount - closeCount }

        func makeEnvironment() -> TrialVoiceEnvironment {
            TrialVoiceEnvironment(
                openMicrophone: { [weak self] _, _ in
                    guard let self else { return TrackedMicrophone() }
                    if let openError = self.openError { throw openError }
                    self.openCount += 1
                    return TrackedMicrophone(onClose: { [weak self] in
                        self?.closeCount += 1
                    })
                },
                makeAppleRecognizer: { [weak self] _ in
                    guard let self else { return StubLiveEngine() }
                    self.appleEngineCreationCount += 1
                    if self.holdAppleSetup {
                        return try await withCheckedThrowingContinuation { cont in
                            self.pendingAppleSetups.append(cont)
                        }
                    }
                    let engine = StubLiveEngine()
                    self.activeAppleEngines.append(engine)
                    return engine
                },
                makeRecorder: { [weak self] in
                    let rec = UtteranceRecorder()
                    if let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
                       let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4000),
                       let data = pcm.floatChannelData {
                        pcm.frameLength = 4000
                        for i in 0..<4000 {
                            data[0][i] = 0.25 * sin(Float(i) * 0.1)
                        }
                        rec.record(pcm, voicedFrameOffsets: [0])
                    }
                    self?.lastRecorder = rec
                    return rec
                },
                transcribeLocal: { [weak self] samples, language in
                    guard let self else { return .notReady }
                    if let immediate = self.immediateLocalOutcome {
                        return immediate
                    }
                    return await withCheckedContinuation { cont in
                        self.pendingLocalDecodes.append((samples, language, { outcome in
                            cont.resume(returning: outcome)
                        }))
                    }
                },
                checkMicrophoneAllowed: { [weak self] in self?.micAllowed ?? false },
                checkSpeechRecognitionAllowed: { [weak self] in self?.speechAllowed ?? false },
                cancelMicrophoneCheck: { },
                routeRestartDelay: .milliseconds(25)
            )
        }

        func finishOldestPendingDecode(with outcome: ModelTranscriptOutcome) {
            guard !pendingLocalDecodes.isEmpty else { return }
            let item = pendingLocalDecodes.removeFirst()
            item.resume(outcome)
        }

        func finishAllPendingDecodes(with outcome: ModelTranscriptOutcome) {
            let items = pendingLocalDecodes
            pendingLocalDecodes.removeAll()
            for item in items { item.resume(outcome) }
        }
    }

    private var suites: [String] = []
    private var tempRoots: [URL] = []

    override func setUp() async throws {
        AccessibleTexts.enable(true)
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        for suite in suites {
            InMemoryDefaults().removePersistentDomain(forName: suite)
        }
        suites = []
        for root in tempRoots {
            try? FileManager.default.removeItem(at: root)
        }
        tempRoots = []
        AppearanceStore.shared.follow(AppSettings(defaults: nil))
        AppearanceStore.shared.set(AppearanceStyle())
        L10n.setSelection(.system)
    }

    private func makeDefaults(_ label: String = "voice-trial") -> (name: String, defaults: UserDefaults) {
        let name = "app.hyperglide.tests.\(label).\(UUID().uuidString)"
        suites.append(name)
        let defaults = InMemoryDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (name, defaults)
    }

    private func makeTempRoot(_ label: String = "models") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hg-test-09-\(label)-\(UUID().uuidString)", isDirectory: true)
        tempRoots.append(url)
        return url
    }

    private func makeSettings(_ defaults: UserDefaults? = nil, language: InterfaceLanguage = .polish, voiceLocale: String = "pl-PL") -> AppSettings {
        let resolved = defaults ?? makeDefaults().defaults
        let settings = AppSettings(defaults: resolved, preferredLanguages: ["pl-PL"])
        settings.interfaceLanguage = language
        if !voiceLocale.isEmpty {
            settings.voiceLocale = voiceLocale
        }
        settings.cliInstallCheck = { _ in false }
        AppearanceStore.shared.follow(settings)
        return settings
    }

    private func makeModelStore(
        selection: VoiceAccuracy = .parakeetV3,
        installed: Bool = false,
        ready: Bool = false,
        downloader: VoiceModelStore.Downloader? = nil,
        loader: VoiceModelStore.Loader? = nil
    ) -> VoiceModelStore {
        let root = makeTempRoot()
        let perf = PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false })
        let stubDecoder: VoiceModelStore.Decoder? = ready ? { @Sendable _, _ in .text("Pokaż komendy") } : nil
        return VoiceModelStore(
            selection: selection,
            root: root,
            decoder: stubDecoder,
            loader: loader ?? { @Sendable _, _ in { @Sendable _, _ in .text("Pokaż komendy") } },
            downloader: downloader ?? { @Sendable _, _, progress in progress(1.0) },
            isDownloaded: { kind, _ in kind != .appleOnly && installed },
            perf: perf,
            observeMemoryPressure: false
        )
    }

    private func makeController(
        _ settings: AppSettings,
        initialPage: OnboardingPage = .microphone,
        permissions: StubPermissions? = nil,
        voiceModel: VoiceModelStore? = nil,
        trialVoiceSession: TrialVoiceSession? = nil,
        trialGate: TrialShortcutGate? = nil,
        onWillBeginTrialVoice: (@MainActor () -> Bool)? = nil,
        isWindowNotOccluded: (@MainActor (NSWindow) -> Bool)? = nil,
        occlusionReportDelay: Duration = .seconds(1),
        workspaceNotificationCenter: NotificationCenter = NotificationCenter()
    ) -> OnboardingWindowController {
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        let controller = OnboardingWindowController(
            settings: settings,
            initialPage: initialPage,
            claudeStatus: { ClaudeStatus() },
            permissions: permissions ?? StubPermissions(),
            hotKeyName: "⌃⌥Space",
            keys: keys,
            codexStatusProvider: { nil },
            codexAccount: { CodexAccountMark(revision: 0, signedIn: false) },
            makeProviderState: {
                UIProviderSetupState(
                    testConnection: { _ in ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok") },
                    listProviderModels: { _, _ in [] },
                    openCodeSignIn: { .absent }
                )
            },
            voiceModel: voiceModel ?? makeModelStore(),
            trialVoiceSession: trialVoiceSession,
            trialGate: trialGate,
            onWillBeginTrialVoice: onWillBeginTrialVoice,
            isWindowNotOccluded: isWindowNotOccluded ?? { $0.occlusionState.contains(.visible) },
            occlusionReportDelay: occlusionReportDelay,
            workspaceNotificationCenter: workspaceNotificationCenter,
            yieldToPreviousApp: {}
        )
        controller.windowForTesting.alphaValue = 0
        controller.windowForTesting.ignoresMouseEvents = true
        return controller
    }

    private func voiceDomainSnapshot(_ defaults: UserDefaults, domain: String) -> [String: Any] {
        let all = defaults.persistentDomain(forName: domain) ?? [:]
        let voiceKeys: Set<String> = ["voiceAccuracy", "localPushToTalk", "appleSpeechConsent"]
        return all.filter { voiceKeys.contains($0.key) }
    }

    private func settle(_ window: NSWindow, milliseconds: Int = 100) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(milliseconds))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func texts(in window: NSWindow) async throws -> [String] {
        _ = AccessibleTexts.all(in: window)
        try await settle(window, milliseconds: 50)
        return AccessibleTexts.all(in: window)
    }

    // MARK: - Model na Macu (exact keys, background download, mic-only, zero Apple Speech even before download finishes)

    func testLocalModelSavesExactKeysImmediatelyStartsDownloadRequestsOnlyMicAndNeverCallsAppleSpeech() async throws {
        for initialConsent in [AppleSpeechConsent.undecided, .denied, .granted] {
            for micOutcome in [PermissionState.granted, .denied] {
                let (domain, defaults) = makeDefaults("local-\(initialConsent)-\(micOutcome)")
                let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
                if initialConsent != .undecided {
                    settings.setAppleSpeechConsent(initialConsent)
                }
                let beforeVoiceKeys = voiceDomainSnapshot(defaults, domain: domain)

                let permissions = StubPermissions()
                permissions.states[.microphone] = .notDetermined
                permissions.states[.speechRecognition] = .notDetermined
                permissions.requestResults[.microphone] = micOutcome

                let downloadStarted = AtomicFlag()
                let downloadGate = AsyncStream<Void>.makeStream()
                let modelStore = makeModelStore(
                    installed: false,
                    ready: false,
                    downloader: { @Sendable _, _, progress in
                        downloadStarted.value = true
                        progress(0.42)
                        for await _ in downloadGate.stream { break }
                    }
                )
                let controller = makeController(settings, initialPage: .microphone, permissions: permissions, voiceModel: modelStore)
                let voice = controller.voiceStateForTesting
                defer {
                    downloadGate.continuation.finish()
                    modelStore.cancelPreparation()
                    controller.windowForTesting.close()
                }

                // Selecting radio row alone writes NOTHING, downloads NOTHING, asks NOTHING.
                voice.select(.localModel)
                XCTAssertEqual(Set(voiceDomainSnapshot(defaults, domain: domain).keys), Set(beforeVoiceKeys.keys))
                XCTAssertEqual(permissions.requested, [])
                XCTAssertFalse(downloadStarted.value)

                // Activating "Model na Macu" saves Parakeet + localPushToTalk IMMEDIATELY (even before download ends).
                let task = voice.activateLocalModel()
                XCTAssertEqual(defaults.string(forKey: "voiceAccuracy"), VoiceAccuracy.parakeetV3.rawValue)
                XCTAssertEqual(defaults.object(forKey: "localPushToTalk") as? Bool, true)
                XCTAssertTrue(settings.localPushToTalkWasChosen)
                XCTAssertEqual(settings.appleSpeechConsent, initialConsent)
                if initialConsent == .undecided {
                    XCTAssertNil(defaults.object(forKey: "appleSpeechConsent"))
                } else {
                    XCTAssertEqual(defaults.string(forKey: "appleSpeechConsent"), initialConsent.rawValue)
                }

                await task?.value
                try await eventually { downloadStarted.value }

                XCTAssertEqual(permissions.requested, [.microphone])
                XCTAssertTrue(downloadStarted.value)
                XCTAssertEqual(voice.micDeniedNotice, micOutcome != .granted)
                XCTAssertFalse(voice.speechDeniedNotice)

                // Verify real SpeechListener makes ZERO calls to Apple Speech even while downloading!
                var appleSpeechPrompts = 0
                var appleRecognizersMade = 0
                var micPromptsFromListener = 0
                let env = SpeechEnvironment(
                    requestSpeechRecognition: { appleSpeechPrompts += 1; return .authorized },
                    requestMicrophone: { micPromptsFromListener += 1; return .authorized },
                    microphoneAllowed: { true },
                    openMicrophone: { _, _, _ in TrackedMicrophone() },
                    makeRecognizer: { _ in appleRecognizersMade += 1; return StubLiveEngine() },
                    makeRecorder: { UtteranceRecorder() },
                    perf: PerfTrace(file: self.makeTempRoot().appendingPathComponent("p.jsonl"), isEnabled: { false })
                )
                let listener = SpeechListener(settings: settings, voiceModel: modelStore, environment: env)
                do {
                    try await listener.start(mode: .pushToTalk)
                    XCTFail("push-to-talk must refuse before local model is ready (no Apple fallback)")
                } catch SpeechListenerError.localModelNotReady {}
                XCTAssertEqual(appleSpeechPrompts, 0)
                XCTAssertEqual(appleRecognizersMade, 0)
                XCTAssertEqual(micPromptsFromListener, 0)

                downloadGate.continuation.yield(())
                downloadGate.continuation.finish()
                await modelStore.waitForPreparation()
                XCTAssertEqual(modelStore.state, .ready)
            }
        }
    }

    // MARK: - Apple Speech consent flow, denial, and NO late auto-save after System Settings change or Skip

    func testAppleSpeechDenialOrLeavingStepNeverSavesLaterOnSystemSettingsChange() async throws {
        // 1. Declining Hyperglide consent writes NOTHING and Return never grants consent.
        do {
            let (domain, defaults) = makeDefaults("apple-decline-hg")
            let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
            let permissions = StubPermissions()
            let controller = makeController(settings, initialPage: .microphone, permissions: permissions)
            let voice = controller.voiceStateForTesting
            defer { controller.windowForTesting.close() }

            voice.select(.appleSpeech)
            XCTAssertTrue(voice.needsAppleHyperglideConsent)
            let window = controller.windowForTesting
            try await settle(window)
            let returnEvent = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
                windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            ))
            _ = window.performKeyEquivalent(with: returnEvent)
            try await settle(window, milliseconds: 40)
            XCTAssertTrue(voiceDomainSnapshot(defaults, domain: domain).isEmpty)
            XCTAssertEqual(permissions.requested, [])

            voice.declineAppleHyperglideConsent()
            XCTAssertTrue(voiceDomainSnapshot(defaults, domain: domain).isEmpty)
            XCTAssertEqual(permissions.requested, [])
        }

        // 2. Apple Speech -> Allow -> macOS denies -> Skip to Step 7 ->
        //    later user enables mic & speech in System Settings -> MUST NOT save consent or engine!
        do {
            let (domain, defaults) = makeDefaults("w5-skip-after-denial")
            let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
            let permissions = StubPermissions()
            permissions.requestResults[.microphone] = .denied
            let controller = makeController(settings, initialPage: .microphone, permissions: permissions)
            let voice = controller.voiceStateForTesting
            defer { controller.windowForTesting.close() }

            voice.select(.appleSpeech)
            await voice.acceptAppleHyperglideConsentAndRequestMacOS()?.value
            XCTAssertEqual(permissions.requested, [.microphone])
            XCTAssertTrue(voice.micDeniedNotice)
            XCTAssertTrue(voiceDomainSnapshot(defaults, domain: domain).isEmpty)

            // User clicks Skip (moves to Step 7).
            controller.pagerForTesting.skip()
            XCTAssertEqual(controller.pagerForTesting.page, .trial)

            // User later enables mic & speech in System Settings while wizard is still open.
            permissions.states[.microphone] = .granted
            permissions.states[.speechRecognition] = .granted
            controller.refreshPermissionsForTesting()

            XCTAssertTrue(voiceDomainSnapshot(defaults, domain: domain).isEmpty, "W5: System Settings change after Skip must NEVER save Apple Speech")
            XCTAssertEqual(settings.appleSpeechConsent, .undecided)
            XCTAssertEqual(settings.voiceAccuracy, .parakeetV3)
        }

        // 3. Even while staying on Step 6 after denial, System Settings polling NEVER auto-saves!
        do {
            let (domain, defaults) = makeDefaults("w5-stay-after-denial")
            let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
            let permissions = StubPermissions()
            permissions.requestResults[.microphone] = .granted
            permissions.requestResults[.speechRecognition] = .denied
            let controller = makeController(settings, initialPage: .microphone, permissions: permissions)
            let voice = controller.voiceStateForTesting
            defer { controller.windowForTesting.close() }

            voice.select(.appleSpeech)
            await voice.acceptAppleHyperglideConsentAndRequestMacOS()?.value
            XCTAssertEqual(permissions.requested, [.microphone, .speechRecognition])
            XCTAssertTrue(voice.speechDeniedNotice)
            XCTAssertTrue(voiceDomainSnapshot(defaults, domain: domain).isEmpty)

            // Polling sees speech granted in System Settings -> clears notice, still writes NOTHING!
            permissions.states[.speechRecognition] = .granted
            controller.refreshPermissionsForTesting()
            XCTAssertFalse(voice.speechDeniedNotice)
            XCTAssertTrue(voiceDomainSnapshot(defaults, domain: domain).isEmpty, "W5: polling must never write consent or engine")

            // Only a direct conscious click in Step 6 commits the exact two keys.
            await voice.acceptAppleHyperglideConsentAndRequestMacOS()?.value
            let saved = voiceDomainSnapshot(defaults, domain: domain)
            XCTAssertEqual(Set(saved.keys), ["appleSpeechConsent", "voiceAccuracy"])
            XCTAssertEqual(defaults.string(forKey: "appleSpeechConsent"), AppleSpeechConsent.granted.rawValue)
            XCTAssertEqual(defaults.string(forKey: "voiceAccuracy"), VoiceAccuracy.appleOnly.rawValue)
            XCTAssertNil(defaults.object(forKey: "localPushToTalk"))
        }
    }

    // MARK: - Typing, unsupported language, reopened selection rules, and Cohere preservation

    func testTypingUnsupportedLanguageAndReopenedRulesPreserveCohereAndNeverWriteUnasked() async throws {
        // Typing writes zero keys.
        do {
            let (domain, defaults) = makeDefaults("typing")
            let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
            let permissions = StubPermissions()
            let downloadCalled = AtomicFlag()
            let controller = makeController(settings, initialPage: .microphone, permissions: permissions,
                                            voiceModel: makeModelStore(downloader: { @Sendable _, _, _ in downloadCalled.value = true }))
            defer { controller.windowForTesting.close() }

            controller.voiceStateForTesting.select(.typing)
            XCTAssertTrue(controller.voiceStateForTesting.canAdvanceDirectly)
            controller.pagerForTesting.next()
            XCTAssertEqual(permissions.requested, [])
            XCTAssertFalse(downloadCalled.value)
            XCTAssertTrue(voiceDomainSnapshot(defaults, domain: domain).isEmpty)
        }

        // Unsupported language marks language ONCE, disables local model, shows footnote in PL & EN.
        for (language, expectedLang, expectedFootnote) in [
            (InterfaceLanguage.polish, "japoński", "Rozmowa i mikrofon w pasku wymagają osobnej zgody na Apple Speech."),
            (InterfaceLanguage.english, "Japanese", "Talk and the bar microphone require separate permission for Apple Speech."),
        ] {
            let (domain, defaults) = makeDefaults("unsupported-\(language)")
            let settings = makeSettings(defaults, language: language, voiceLocale: "ja-JP")
            let controller = makeController(settings, initialPage: .microphone)
            let window = controller.windowForTesting
            defer { window.close() }
            try await settle(window)

            XCTAssertFalse(controller.voiceStateForTesting.isLocalModelSupportedForCurrentLanguage)
            controller.voiceStateForTesting.select(.localModel)
            XCTAssertNil(controller.voiceStateForTesting.selectedChoice)
            XCTAssertNil(controller.voiceStateForTesting.activateLocalModel())
            XCTAssertTrue(voiceDomainSnapshot(defaults, domain: domain).isEmpty)

            let shown = try await texts(in: window)
            let langMentions = shown.filter { $0.localizedCaseInsensitiveContains(expectedLang) }
            XCTAssertEqual(langMentions.count, 1, "D9: unsupported language should appear once, got \(langMentions)")
            XCTAssertTrue(shown.contains(expectedFootnote))
        }

        // Case 1: Reopened user with default localPushToTalk == true (never toggled)
        // sees "Model na Macu" selected, writes ZERO keys on open/skip, does NOT promise "głos zostaje na Macu" yet,
        // and does NOT advance directly until consciously confirmed ("Użyj modelu" / "Pobierz i użyj").
        do {
            let (domain, defaults) = makeDefaults("w8-default-local")
            let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
            settings.markOnboardingCompleted()
            XCTAssertTrue(settings.localPushToTalk)
            XCTAssertFalse(settings.localPushToTalkWasChosen)

            let permissions = StubPermissions()
            permissions.states[.microphone] = .granted
            let controller = makeController(settings, initialPage: .microphone, permissions: permissions)
            let window = controller.windowForTesting
            defer { window.close() }
            try await settle(window)

            XCTAssertEqual(controller.voiceStateForTesting.selectedChoice, .localModel)
            XCTAssertFalse(controller.voiceStateForTesting.isLocalSaved, "N1: default unchosen localPushToTalk is NOT saved")
            XCTAssertFalse(controller.voiceStateForTesting.canAdvanceDirectly, "N1: must require conscious save before Next")
            let shownBefore = try await texts(in: window)
            XCTAssertFalse(
                shownBefore.contains("Przy przytrzymaniu skrótu głos zostaje na Macu."),
                "N1: must not claim voice stays on Mac before localPushToTalk is actually saved"
            )
            controller.pagerForTesting.skip()
            XCTAssertTrue(voiceDomainSnapshot(defaults, domain: domain).isEmpty, "reopened default local writes nothing unasked")
        }

        // Case 2: Reopened user with saved Cohere (`.best`) and mic denied ->
        // clicking activateLocalModel asks ONLY for mic, KEEPS `.best`, NEVER writes `.parakeetV3`, NEVER downloads Parakeet!
        do {
            let (_, defaults) = makeDefaults("w8-cohere-preserved")
            let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
            settings.voiceAccuracy = .best
            settings.markOnboardingCompleted()

            let permissions = StubPermissions()
            permissions.states[.microphone] = .notDetermined
            permissions.requestResults[.microphone] = .granted
            let parakeetDownloadCalled = AtomicFlag()
            let store = makeModelStore(
                selection: .best,
                installed: true,
                ready: false,
                downloader: { @Sendable kind, _, _ in
                    if kind == .parakeetV3 { parakeetDownloadCalled.value = true }
                }
            )
            let controller = makeController(settings, initialPage: .microphone, permissions: permissions, voiceModel: store)
            defer { controller.windowForTesting.close() }

            XCTAssertEqual(controller.voiceStateForTesting.selectedChoice, .localModel)
            XCTAssertEqual(controller.voiceStateForTesting.effectiveLocalModel, .best)
            await controller.voiceStateForTesting.activateLocalModel()?.value

            XCTAssertEqual(permissions.requested, [.microphone])
            XCTAssertEqual(settings.voiceAccuracy, .best, "W8: Cohere must NEVER be replaced with Parakeet")
            XCTAssertEqual(defaults.string(forKey: "voiceAccuracy"), VoiceAccuracy.best.rawValue)
            XCTAssertFalse(parakeetDownloadCalled.value, "W8: must never download Parakeet when Cohere is saved")
            XCTAssertNil(defaults.object(forKey: "appleSpeechConsent"))
        }

        // Case 3: Reopened user with localPushToTalk == false AND appleSpeechConsent == .granted -> shows .appleSpeech.
        do {
            let (domain, defaults) = makeDefaults("w8-apple-off")
            let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
            settings.localPushToTalk = false
            settings.setAppleSpeechConsent(.granted)
            settings.markOnboardingCompleted()
            let before = voiceDomainSnapshot(defaults, domain: domain)

            let permissions = StubPermissions()
            permissions.states[.microphone] = .granted
            permissions.states[.speechRecognition] = .granted
            let controller = makeController(settings, initialPage: .microphone, permissions: permissions)
            defer { controller.windowForTesting.close() }

            XCTAssertEqual(controller.voiceStateForTesting.selectedChoice, .appleSpeech)
            XCTAssertTrue(controller.voiceStateForTesting.canAdvanceDirectly)
            controller.pagerForTesting.next()
            XCTAssertEqual(Set(voiceDomainSnapshot(defaults, domain: domain).keys), Set(before.keys))
        }

        // Case 4: Reopened user with localPushToTalk == false AND no Apple consent -> NOTHING selected (nil)!
        do {
            let (domain, defaults) = makeDefaults("w8-none")
            let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
            settings.localPushToTalk = false
            settings.markOnboardingCompleted()
            let before = voiceDomainSnapshot(defaults, domain: domain)

            let controller = makeController(settings, initialPage: .microphone)
            defer { controller.windowForTesting.close() }

            XCTAssertNil(controller.voiceStateForTesting.selectedChoice, "W8: nothing selected when local off and no Apple consent")
            controller.pagerForTesting.skip()
            XCTAssertEqual(Set(voiceDomainSnapshot(defaults, domain: domain).keys), Set(before.keys))
        }
    }

    // MARK: - Real command evaluation, catalog customization, long quote truncation, zero AI

    func testTrialEvaluatesEveryCatalogCommandRespectsCustomizationTruncatesLongQuotesAndCallsZeroAI() async throws {
        for language in [InterfaceLanguage.polish, .english] {
            let (domain, defaults) = makeDefaults("trial-catalog-\(language)")
            let settings = makeSettings(defaults, language: language, voiceLocale: "pl-PL")
            settings.model = "sonnet"
            settings.effort = "low"
            settings.activateAI(model: "sonnet")
            let beforeDomain = defaults.persistentDomain(forName: domain) ?? [:]
            let permissions = StubPermissions()
            let controller = makeController(settings, initialPage: .trial, permissions: permissions)
            let trial = controller.trialStateForTesting
            defer { controller.windowForTesting.close() }

            for entry in SettingsCommandCatalog.allEntries {
                let sample = language == .polish
                    ? (entry.polish.copyText + entry.dictation)
                    : (entry.english.copyText + entry.dictation)
                trial.submit(sample)

                if entry.expected == .help {
                    XCTAssertEqual(trial.outcome, .commandsList(OnboardingTrialEvaluator.activeCatalogGroups(for: settings)))
                } else {
                    guard case .worksAfterClosing(let input, let recognized) = trial.outcome else {
                        XCTFail("Expected .worksAfterClosing for \(entry.id) '\(sample)' (\(language)), got \(String(describing: trial.outcome))")
                        continue
                    }
                    XCTAssertEqual(input, sample)
                    XCTAssertTrue(entry.matchesAction(recognized))
                }
            }

            XCTAssertEqual(settings.model, "sonnet")
            XCTAssertEqual(settings.effort, "low")
            XCTAssertEqual(permissions.requested, [])
            XCTAssertEqual(Set((defaults.persistentDomain(forName: domain) ?? [:]).keys), Set(beforeDomain.keys))
        }

        // Disabled command hidden & customized builtin phrase shown in "Pokaż komendy"
        do {
            let settings = makeSettings(language: .polish)
            settings.disableCommand(.openT3)
            XCTAssertTrue(settings.setBuiltinPhrase("Moja własna lista", for: "show"))
            let groups = OnboardingTrialEvaluator.activeCatalogGroups(for: settings)
            let allItems = groups.flatMap(\.items)
            XCTAssertFalse(allItems.contains { $0.id == "openT3" }, "D4: disabled command must be omitted")
            XCTAssertEqual(allItems.first(where: { $0.id == "show" })?.phrase, "Moja własna lista")
        }

        // Huge 5,000-character unrecognized paste is truncated cleanly in displayQuote
        let huge = String(repeating: "bardzo długi tekst ", count: 300)
        let truncated = OnboardingTrialEvaluator.displayQuote(huge)
        XCTAssertLessThanOrEqual(truncated.count, OnboardingTrialEvaluator.maxDisplayedQuoteCharacters + 1)
        XCTAssertTrue(truncated.hasSuffix("…"))

        // Shelf-like phrases never trigger AI or Shelf interpretation
        do {
            let settings = makeSettings(language: .polish)
            settings.activateAI(model: "sonnet")
            settings.modelInterpretsCommands = true
            let controller = makeController(settings, initialPage: .trial)
            let trial = controller.trialStateForTesting
            defer { controller.windowForTesting.close() }

            for text in ["Pokaż kamienie", "Streść tę stronę", "Wrzuć ten ostatni screen z półki do T3 Code", "Znajdź na półce tamtą notatkę o spotkaniu"] {
                trial.submit(text)
                XCTAssertEqual(trial.outcome, .unrecognized(input: text))
                XCTAssertFalse(settings.hasSeenInterpretationNotice)
            }
        }
    }

    // MARK: - Isolated TrialVoiceSession (immediate start on press, two fast holds, zero mic leak, zero text leak)

    func testTwoFastHoldsDuringSlowLocalDecodeNeverLeaveMicOpenOrLeakTranscriptAndStartImmediatelyOnPress() async throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let permissions = StubPermissions()
        permissions.states[.microphone] = .granted
        let readyModel = makeModelStore(selection: .parakeetV3, installed: true, ready: true)

        let rig = TrialVoiceRig()
        rig.immediateLocalOutcome = nil // Slow model decode controlled by test!
        let session = TrialVoiceSession(settings: settings, voiceModel: readyModel, environment: rig.makeEnvironment())

        var barTranscripts: [String] = []
        let gate = TrialShortcutGate(
            onBarPress: { barTranscripts.append("BAR_PRESS") },
            onBarRelease: { barTranscripts.append("BAR_RELEASE") }
        )
        let controller = makeController(settings, initialPage: .trial, permissions: permissions,
                                        voiceModel: readyModel, trialVoiceSession: session, trialGate: gate)
        let trial = controller.trialStateForTesting
        defer { controller.windowForTesting.close() }
        controller.syncTrialGateForTesting()

        // Hold #1 opens microphone IMMEDIATELY on press (0 ms, no 200 ms hold threshold!).
        gate.hotKeyPressed()
        XCTAssertEqual(session.phase, .recording, "W7: recording must start immediately on press")
        XCTAssertTrue(session.isMicrophoneOpen)
        XCTAssertEqual(rig.openCount, 1)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)

        // Release #1: microphone closes SYNCHRONOUSLY, enters .decoding (waiting on slow local model).
        gate.hotKeyReleased()
        XCTAssertFalse(session.isMicrophoneOpen, "mic must close immediately on release")
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)
        XCTAssertEqual(session.phase, .decoding)
        await Task.yield()
        XCTAssertEqual(rig.pendingLocalDecodes.count, 1)

        // Before decode #1 returns, user presses Hold #2!
        gate.hotKeyPressed()
        XCTAssertEqual(session.phase, .recording)
        XCTAssertEqual(rig.openCount, 2)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)

        // Late decode #1 arrives WHILE Hold #2 is recording -> MUST BE DROPPED (never hits trial or bar)!
        rig.finishOldestPendingDecode(with: .text("usuń wszystkie pliki"))
        await Task.yield()
        XCTAssertNil(trial.outcome, "B2: cancelled decode #1 must be dropped")
        XCTAssertEqual(session.phase, .recording, "B1: late decode #1 must NOT corrupt recording #2 state")
        XCTAssertTrue(session.isMicrophoneOpen)

        // Release #2: mic #2 closes IMMEDIATELY!
        gate.hotKeyReleased()
        XCTAssertFalse(session.isMicrophoneOpen, "B1: mic #2 must close on release")
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)
        XCTAssertEqual(session.phase, .decoding)
        await Task.yield()
        XCTAssertEqual(rig.pendingLocalDecodes.count, 1)

        // Decode #2 finishes -> delivers ONLY to Step 7 trial!
        rig.finishOldestPendingDecode(with: .text("Pokaż komendy"))
        let commands = OnboardingTrialEvaluator.activeCatalogGroups(for: settings)
        try await eventually { session.phase == .idle && trial.outcome == .commandsList(commands) }
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(trial.outcome, .commandsList(commands))
        XCTAssertTrue(barTranscripts.isEmpty, "B2: nothing ever reaches the bar")
        XCTAssertEqual(rig.appleEngineCreationCount, 0, "local model must never create Apple recognizer")
        XCTAssertEqual(rig.openCount, rig.closeCount)
    }

    // MARK: - Esc during speaking stops mic without closing wizard (real monitor + window order!)

    func testEscapeWhileSpeakingStopsMicWithoutClosingWizardEvenAfterMonitorRunsFirst() async throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let permissions = StubPermissions()
        permissions.states[.microphone] = .granted
        let readyModel = makeModelStore(selection: .parakeetV3, installed: true, ready: true)

        let rig = TrialVoiceRig()
        let session = TrialVoiceSession(settings: settings, voiceModel: readyModel, environment: rig.makeEnvironment())
        let controller = makeController(settings, initialPage: .trial, permissions: permissions,
                                        voiceModel: readyModel, trialVoiceSession: session)
        let window = controller.windowForTesting
        let trial = controller.trialStateForTesting
        defer { window.close() }
        controller.syncTrialGateForTesting()

        var closeCount = 0
        controller.flowForTesting.onCloseWindow = { closeCount += 1 }

        // Start recording in Step 7.
        trial.pressVoice()
        XCTAssertEqual(session.phase, .recording)
        XCTAssertTrue(session.isMicrophoneOpen)

        // Simulate EXACT app event order:
        // 1. When another app has focus (!windowIsKey), activity.onEscape stops trial mic without closing wizard.
        func dispatchActivityMonitorEscape(windowIsKey: Bool) {
            if !windowIsKey {
                _ = controller.cancelTrialVoiceIfActive()
            }
        }
        dispatchActivityMonitorEscape(windowIsKey: false)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(closeCount, 0)

        // 2. When OnboardingWindow has focus (windowIsKey == true):
        //    activity.onEscape skips, then AppKit delivers Esc to OnboardingWindow -> stops mic, wizard stays OPEN!
        trial.pressVoice()
        XCTAssertEqual(session.phase, .recording)
        dispatchActivityMonitorEscape(windowIsKey: true)
        let esc1 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 10.0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
        _ = window.performKeyEquivalent(with: esc1)

        XCTAssertEqual(session.phase, .idle, "W1: first Esc must stop the microphone")
        XCTAssertFalse(session.isMicrophoneOpen)
        XCTAssertEqual(closeCount, 0, "W1: first Esc during speaking must NOT close the wizard window")

        // Repeated Esc (key held down) is ignored.
        let escRepeat = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 10.1,
            windowNumber: window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: true, keyCode: 53
        ))
        _ = window.performKeyEquivalent(with: escRepeat)
        XCTAssertEqual(closeCount, 0, "key repeat Esc must not close the wizard")

        // Second fresh Esc (now mic is idle) closes the wizard cleanly.
        let esc2 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 11.0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
        _ = window.performKeyEquivalent(with: esc2)
        XCTAssertEqual(closeCount, 1, "second Esc when mic is idle closes the wizard")
    }

    // MARK: - Single TrialShortcutGate (key held across enter/exit boundaries + ⌘D / bar mic blocked)

    func testShortcutGateHandlesKeyHeldAcrossEnterAndExitAndBlocksBarVoice() {
        var barPTT = PushToTalkStateMachine()
        var barPresses = 0
        var barReleases = 0
        var barCancels = 0
        var trialPresses = 0
        var trialReleases = 0
        var trialCancels = 0

        let gate = TrialShortcutGate(
            onBarPress: {
                barPresses += 1
                _ = barPTT.hotkeyPressed(pttEnabled: true)
            },
            onBarRelease: {
                barReleases += 1
                _ = barPTT.hotkeyReleased()
            },
            onCancelBarCaptureAndResetPTT: {
                barCancels += 1
                _ = barPTT.resetAll()
            },
            onTrialPress: { trialPresses += 1 },
            onTrialRelease: { trialReleases += 1 },
            onTrialCancel: { trialCancels += 1 }
        )

        // User holds shortcut BEFORE entering Step 7 -> enters Step 7 -> releases -> exits Step 7 ->
        // VERY NEXT press outside Step 7 MUST work on the first try!
        XCTAssertFalse(gate.blocksBarVoice)
        gate.hotKeyPressed()
        XCTAssertTrue(barPTT.isKeyDown)
        XCTAssertEqual(barPresses, 1)

        gate.trialDidOpen()
        XCTAssertTrue(gate.blocksBarVoice, "W4: ⌘D and bar mic blocked while trial open")
        XCTAssertEqual(barCancels, 1, "entering trial cancels bar capture and resets bar PTT")
        XCTAssertFalse(barPTT.isKeyDown, "bar PTT key state reset cleanly")
        XCTAssertEqual(gate.keyOwner, .swallowed)

        // Release inside trial -> swallowed by BOTH sides!
        gate.hotKeyReleased()
        XCTAssertEqual(barReleases, 0)
        XCTAssertEqual(trialReleases, 0)
        XCTAssertEqual(gate.keyOwner, .none)

        // Hold inside trial -> exit trial while STILL held!
        gate.hotKeyPressed()
        XCTAssertEqual(trialPresses, 1)
        XCTAssertEqual(barPresses, 1, "shared PTT machine never sees trial press")

        gate.trialDidClose()
        XCTAssertFalse(gate.blocksBarVoice, "W4: ⌘D and bar mic re-enabled after trial closes")
        XCTAssertEqual(trialCancels, 1, "leaving trial cancels trial mic immediately")
        XCTAssertEqual(gate.keyOwner, .swallowed)

        // Physical release outside trial -> swallowed by BOTH sides!
        gate.hotKeyReleased()
        XCTAssertEqual(barReleases, 0)
        XCTAssertEqual(trialReleases, 0)

        // VERY NEXT press outside trial works IMMEDIATELY on the FIRST try!
        gate.hotKeyPressed()
        XCTAssertEqual(barPresses, 2)
        XCTAssertTrue(barPTT.isKeyDown)
        gate.hotKeyReleased()
        XCTAssertEqual(barReleases, 1)
        XCTAssertFalse(barPTT.isKeyDown)
    }

    // MARK: - Esc or error during held mic button ignores mouse jitter until release + fresh press

    func testEscapeAndErrorDuringHeldMicButtonIgnoreJitterUntilFreshPress() {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let permissions = StubPermissions()
        permissions.states[.microphone] = .granted
        let readyModel = makeModelStore(selection: .parakeetV3, installed: true, ready: true)

        let rig = TrialVoiceRig()
        let session = TrialVoiceSession(settings: settings, voiceModel: readyModel, environment: rig.makeEnvironment())
        let controller = makeController(settings, initialPage: .trial, permissions: permissions,
                                        voiceModel: readyModel, trialVoiceSession: session)
        let trial = controller.trialStateForTesting
        defer { controller.windowForTesting.close() }

        // Mouse down (first DragGesture.onChanged).
        trial.pointerHoldChanged()
        XCTAssertEqual(session.phase, .recording)
        XCTAssertEqual(rig.openCount, 1)

        // Esc pressed while mouse button is STILL physically held!
        trial.cancelVoiceFromEscape()
        XCTAssertEqual(session.phase, .idle)
        XCTAssertFalse(session.isMicrophoneOpen)

        // Mouse jitter (10 subsequent DragGesture.onChanged events while still held) MUST NOT restart recording!
        for _ in 0..<10 {
            trial.pointerHoldChanged()
        }
        XCTAssertEqual(session.phase, .idle, "W3: jitter after Esc must NEVER restart mic")
        XCTAssertEqual(rig.openCount, 1)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)

        // Mouse up ends the cancelled gesture cleanly without committing.
        trial.pointerHoldEnded()
        XCTAssertEqual(session.phase, .idle)
        XCTAssertNil(trial.outcome)

        // A NEW fresh press after release starts recording normally!
        trial.pointerHoldChanged()
        XCTAssertEqual(session.phase, .recording)
        XCTAssertEqual(rig.openCount, 2)
        trial.pointerHoldEnded()
        XCTAssertFalse(session.isMicrophoneOpen)
        XCTAssertEqual(rig.openCount, rig.closeCount)
    }

    // MARK: - Readiness states (including .notDownloaded) & settings change cancels active session

    func testTrialReadinessIncludesInterruptedDownloadAndSettingsChangesCancelActiveSession() async throws {
        // Interrupted download (.notDownloaded with local chosen) surfaces `.notDownloaded` (not silent `.unavailable`).
        let notDownloaded = OnboardingTrialVoiceAvailability.resolve(
            voiceAccuracy: .parakeetV3, localPushToTalk: true, localPushToTalkWasChosen: true,
            appleSpeechConsent: .undecided, hasLocalLanguage: true, micState: .granted,
            speechState: .notDetermined, modelStatus: .notDownloaded, isLocalLoaded: false
        )
        XCTAssertEqual(notDownloaded, .notDownloaded)
        XCTAssertFalse(notDownloaded.isReady)

        // Revoking Apple Speech consent or changing voice locale mid-recording immediately closes mic & drops late text!
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.setAppleSpeechConsent(.granted)
        settings.voiceAccuracy = .appleOnly
        let rig = TrialVoiceRig()
        let session = TrialVoiceSession(settings: settings, voiceModel: makeModelStore(), environment: rig.makeEnvironment())
        var received: [String] = []
        session.onTranscript = { received.append($0) }

        session.press(engine: .appleSpeech)
        try await eventually { rig.activeAppleEngines.first?.onText != nil }
        XCTAssertEqual(session.phase, .recording)
        XCTAssertEqual(rig.activeAppleEngines.count, 1)
        let appleEngine = try XCTUnwrap(rig.activeAppleEngines.first)
        appleEngine.onText?("Pokaż komendy")
        XCTAssertEqual(session.liveTranscript, "Pokaż komendy")

        // Revoke Apple Speech consent mid-recording -> mic closes immediately, late text dropped!
        settings.setAppleSpeechConsent(.denied)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertFalse(session.isMicrophoneOpen)
        XCTAssertEqual(appleEngine.endCount, 1)
        appleEngine.onText?("Pokaż półkę")
        XCTAssertEqual(session.liveTranscript, "")
        XCTAssertTrue(received.isEmpty)

        // Trying Apple Speech without consent does NOTHING (zero mic opens, zero Apple recognizer created).
        session.press(engine: .appleSpeech)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(rig.openCount, 1)
        XCTAssertEqual(rig.appleEngineCreationCount, 1)
    }

    // MARK: - 0.4 s settle cooldown & isARepeat guard on Steps 6 & 7

    func testStepsSixAndSevenEnforceSettleCooldownAndRejectKeyRepeats() throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        let controller = makeController(settings, initialPage: .clicking)
        let pager = controller.pagerForTesting
        let window = controller.windowForTesting
        defer { window.close() }

        var now: TimeInterval = 50.0
        pager.now = { now }

        pager.go(to: .microphone)
        XCTAssertFalse(pager.acceptsPrimaryAction(), "0.4 s cooldown must block primary action right after entering Step 6")

        now += 0.2
        XCTAssertFalse(pager.acceptsPrimaryAction(), "still inside 0.4 s cooldown")

        now += 0.3
        let repeatKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: now,
            windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: true, keyCode: 36
        ))
        XCTAssertFalse(pager.acceptsPrimaryAction(repeatKey), "isARepeat must be rejected on Step 6")
        XCTAssertTrue(pager.acceptsPrimaryAction(nil), "after 0.4 s non-repeat action is accepted")

        pager.go(to: .trial)
        XCTAssertFalse(pager.acceptsPrimaryAction(), "0.4 s cooldown must block Step 7 immediately after transition")
        now += 0.45
        XCTAssertFalse(pager.acceptsFinish(repeatKey), "isARepeat must be rejected on Step 7")
        XCTAssertTrue(pager.acceptsFinish(nil))
    }

    // MARK: - Truthful InfoPlist.strings & lowercase scripts/build_app.sh

    func testInfoPlistUsageDescriptionsMatchExactTruthfulWordingInPLENAndLowercaseBuildScript() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let plURL = root.appendingPathComponent("Sources/Glide/Resources/pl.lproj/InfoPlist.strings")
        let enURL = root.appendingPathComponent("Sources/Glide/Resources/en.lproj/InfoPlist.strings")
        // Lowercase `scripts/` for case-sensitive filesystems!
        let buildScriptURL = root.appendingPathComponent("scripts/build_app.sh")
        XCTAssertTrue(FileManager.default.fileExists(atPath: buildScriptURL.path))

        let pl = try XCTUnwrap(NSDictionary(contentsOf: plURL) as? [String: String])
        let en = try XCTUnwrap(NSDictionary(contentsOf: enURL) as? [String: String])
        let buildScript = try String(contentsOf: buildScriptURL, encoding: .utf8)

        let expectedPLMic = "Hyperglide używa mikrofonu, gdy do niego mówisz. Mowę zamienia na tekst model na tym Macu albo Apple, zależnie od Twojego wyboru."
        let expectedENMic = "Hyperglide uses the microphone when you talk to it. A model on this Mac or Apple turns your speech into text, depending on your choice."
        let expectedPLSpeech = "Apple zamienia Twoją mowę na tekst. Dźwięk może trafić na serwery Apple. Hyperglide używa tego tylko za Twoją zgodą."
        let expectedENSpeech = "Apple turns your speech into text. Audio may be sent to Apple's servers. Hyperglide uses this only with your consent."

        XCTAssertEqual(pl["NSMicrophoneUsageDescription"], expectedPLMic)
        XCTAssertEqual(en["NSMicrophoneUsageDescription"], expectedENMic)
        XCTAssertEqual(pl["NSSpeechRecognitionUsageDescription"], expectedPLSpeech)
        XCTAssertEqual(en["NSSpeechRecognitionUsageDescription"], expectedENSpeech)

        XCTAssertTrue(buildScript.contains("<string>\(expectedENMic)</string>"))
        XCTAssertTrue(buildScript.contains("<string>\(expectedENSpeech)</string>"))
    }

    // MARK: - 3,000-iteration randomized interleaving fuzz test

    func testRandomizedInterleavingsAlwaysLeaveMicClosedNeverLeakAndKeepNormalShortcutWorking() async {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        settings.setAppleSpeechConsent(.granted)
        let permissions = StubPermissions()
        permissions.states[.microphone] = .granted
        permissions.states[.speechRecognition] = .granted
        let readyModel = makeModelStore(selection: .parakeetV3, installed: true, ready: true)

        let rig = TrialVoiceRig()
        rig.immediateLocalOutcome = nil // All local decodes are async and can arrive late!
        let session = TrialVoiceSession(settings: settings, voiceModel: readyModel, environment: rig.makeEnvironment())

        var barPTT = PushToTalkStateMachine()
        var barPressCount = 0
        var barReleaseCount = 0
        var leakedBarTranscripts: [String] = []
        var trialDeliveredCount = 0

        let gate = TrialShortcutGate(
            onBarPress: {
                barPressCount += 1
                _ = barPTT.hotkeyPressed(pttEnabled: true)
            },
            onBarRelease: {
                barReleaseCount += 1
                _ = barPTT.hotkeyReleased()
            },
            onCancelBarCaptureAndResetPTT: {
                _ = barPTT.resetAll()
            }
        )
        let controller = makeController(settings, initialPage: .trial, permissions: permissions,
                                        voiceModel: readyModel, trialVoiceSession: session, trialGate: gate)
        let trial = controller.trialStateForTesting
        defer { controller.windowForTesting.close() }

        // Ensure trial transcripts NEVER touch the bar!
        let originalOnTranscript = session.onTranscript
        session.onTranscript = { text in
            if !gate.isTrialOpen {
                leakedBarTranscripts.append(text)
            }
            trialDeliveredCount += 1
            originalOnTranscript?(text)
        }

        var rng = SplitMix64(state: 0x09_C0DE_2026)
        let iterations = 3_000

        for step in 0..<iterations {
            let op = rng.nextInt(upperBound: 12)
            switch op {
            case 0: // shortcut press
                gate.hotKeyPressed()
            case 1: // shortcut release
                gate.hotKeyReleased()
            case 2: // pointer mic button down / jitter
                if gate.isTrialOpen { trial.pointerHoldChanged() }
            case 3: // pointer mic button up
                if gate.isTrialOpen { trial.pointerHoldEnded() }
            case 4: // Escape
                if gate.isTrialOpen { trial.cancelVoiceFromEscape() }
            case 5: // Enter Step 7 (Trial)
                controller.pagerForTesting.go(to: .trial)
                controller.syncTrialGateForTesting()
            case 6: // Leave Step 7 (step change to Step 6)
                controller.pagerForTesting.go(to: .microphone)
                XCTAssertFalse(session.isMicrophoneOpen, "step \(step): mic must be closed after leaving Step 7")
                XCTAssertEqual(rig.currentlyOpenMicrophones, 0, "step \(step): zero open mics after step change")
            case 7: // Close window
                controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.windowForTesting))
                XCTAssertFalse(session.isMicrophoneOpen, "step \(step): mic must be closed after window close")
                XCTAssertEqual(rig.currentlyOpenMicrophones, 0, "step \(step): zero open mics after window close")
            case 8: // Late local decode completes
                let text = (step % 2 == 0) ? "Pokaż komendy" : "usuń wszystko"
                rig.finishOldestPendingDecode(with: .text(text))
            case 9: // Late Apple Speech text or failure
                if let engine = rig.activeAppleEngines.last {
                    if step % 3 == 0 {
                        engine.onFailure?("late apple failure")
                    } else {
                        engine.onText?("Pokaż komendy")
                    }
                }
            case 10: // Toggle local vs Apple engine
                if settings.voiceAccuracy == .parakeetV3 {
                    settings.voiceAccuracy = .appleOnly
                } else {
                    settings.voiceAccuracy = .parakeetV3
                    settings.localPushToTalk = true
                }
            case 11: // Reset all (sleep / hotkey change — mirrors AppDelegate: gate.resetAll() + ptt.resetAll())
                gate.resetAll()
                _ = barPTT.resetAll()
                XCTAssertFalse(session.isMicrophoneOpen, "step \(step): mic closed after resetAll")
            default:
                break
            }

            // Invariant at every single step: microphone is open IFF session.phase == .recording!
            XCTAssertEqual(session.isMicrophoneOpen, session.phase == .recording, "step \(step)")
            XCTAssertEqual(rig.currentlyOpenMicrophones, session.phase == .recording ? 1 : 0, "step \(step)")
            if !gate.isTrialOpen {
                XCTAssertEqual(session.phase, .idle, "step \(step): trial session must be idle when trial is closed")
                XCTAssertFalse(session.isMicrophoneOpen, "step \(step): mic must be closed when trial is closed")
            }
        }

        // Flush any late pending decodes after final exit and verify clean recovery!
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.windowForTesting))
        gate.hotKeyReleased() // release any key that happened to be held at end of fuzz loop
        rig.finishAllPendingDecodes(with: .text("spóźniony tekst po zamknięciu"))
        await Task.yield()

        XCTAssertFalse(gate.isTrialOpen)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertFalse(session.isMicrophoneOpen)
        XCTAssertEqual(rig.openCount, rig.closeCount, "every opened microphone must be closed")
        XCTAssertTrue(leakedBarTranscripts.isEmpty, "zero trial transcripts may ever leak outside Step 7")
        XCTAssertFalse(barPTT.isKeyDown, "bar PTT key state must be clean")

        // Very next press/release outside Step 7 works normally on the FIRST try!
        let pressesBefore = barPressCount
        let releasesBefore = barReleaseCount
        gate.hotKeyPressed()
        XCTAssertEqual(barPressCount, pressesBefore + 1, "first shortcut press after fuzz exits must reach bar")
        XCTAssertTrue(barPTT.isKeyDown)
        gate.hotKeyReleased()
        XCTAssertEqual(barReleaseCount, releasesBefore + 1)
        XCTAssertFalse(barPTT.isKeyDown)
    }

    // MARK: - More regressions

    /// Consciously choosing "Model na Macu" ALWAYS saves `localPushToTalk = true`
    /// (`localPushToTalkWasChosen == true`) and the local engine (keeping saved Cohere, otherwise Parakeet),
    /// regardless of prior Apple consent, model download state, or onboarding completion. Neither Step 7 nor the bar
    /// `SpeechListener` may ever touch Apple Speech afterwards.
    func testN1LocalModelAlwaysSavesAndNeverTouchesAppleAcrossFullMatrix() async throws {
        let engines: [VoiceAccuracy?] = [nil, .parakeetV3, .best, .appleOnly]
        let consents: [AppleSpeechConsent] = [.undecided, .granted, .denied]
        let modelStates: [(installed: Bool, ready: Bool)] = [(false, false), (true, false), (true, true)]

        for savedEngine in engines {
            for consent in consents {
                for modelState in modelStates {
                    for finished in [false, true] {
                        let (_, defaults) = makeDefaults("n1-matrix")
                        let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
                        if let savedEngine {
                            settings.voiceAccuracy = savedEngine
                        }
                        if consent != .undecided {
                            settings.setAppleSpeechConsent(consent)
                        }
                        if finished {
                            settings.markOnboardingCompleted()
                        }

                        let perms = StubPermissions()
                        perms.states[.microphone] = .granted
                        perms.states[.speechRecognition] = .granted

                        let expectedEngine: VoiceAccuracy = (savedEngine == .best) ? .best : .parakeetV3
                        let store = makeModelStore(
                            selection: expectedEngine,
                            installed: modelState.installed,
                            ready: modelState.ready,
                            downloader: { @Sendable _, _, _ in }
                        )
                        let rig = TrialVoiceRig()
                        let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
                        let controller = makeController(
                            settings,
                            initialPage: .microphone,
                            permissions: perms,
                            voiceModel: store,
                            trialVoiceSession: session
                        )
                        defer { controller.windowForTesting.close() }

                        let voice = controller.voiceStateForTesting
                        voice.select(.localModel)
                        XCTAssertFalse(voice.isLocalSaved, "N1: must not appear saved before conscious activation (\(String(describing: savedEngine)), \(consent), \(modelState), finished=\(finished))")
                        XCTAssertFalse(voice.showsLocalStaysOnMacPromise, "N1: must not show 'głos zostaje na Macu' before saved")
                        XCTAssertFalse(voice.canAdvanceDirectly, "N1: must not skip activation before saving")

                        await voice.activateLocalModel()?.value
                        await store.waitForPreparation()

                        XCTAssertTrue(settings.localPushToTalk, "N1: localPushToTalk must be true")
                        XCTAssertTrue(settings.localPushToTalkWasChosen, "N1: localPushToTalkWasChosen must be true (\(String(describing: savedEngine)), \(consent), finished=\(finished))")
                        XCTAssertEqual(defaults.object(forKey: "localPushToTalk") as? Bool, true)
                        XCTAssertEqual(settings.voiceAccuracy, expectedEngine, "N1: must keep Cohere or save Parakeet")
                        XCTAssertEqual(defaults.string(forKey: "voiceAccuracy"), expectedEngine.rawValue)
                        XCTAssertEqual(settings.appleSpeechConsent, consent, "N1: appleSpeechConsent must remain untouched")
                        XCTAssertTrue(voice.isLocalSaved)
                        XCTAssertTrue(voice.showsLocalStaysOnMacPromise, "N1: promise may appear only after saved")

                        // Step 7 Trial MUST NEVER choose or instantiate Apple Speech!
                        let trialAvailability = OnboardingTrialVoiceAvailability.resolve(
                            settings: settings,
                            micState: .granted,
                            speechState: .granted,
                            voiceModel: store
                        )
                        XCTAssertNotEqual(trialAvailability, .ready(.appleSpeech), "N1: Step 7 must never use Apple after Model na Macu")
                        controller.trialStateForTesting.pressVoice()
                        controller.trialStateForTesting.releaseVoice()
                        XCTAssertEqual(rig.appleEngineCreationCount, 0, "N1: Step 7 must never create Apple recognizer")

                        // Bar SpeechListener push-to-talk MUST NEVER touch Apple Speech!
                        var barAppleCalls = 0
                        let barEnv = SpeechEnvironment(
                            requestSpeechRecognition: { .authorized },
                            requestMicrophone: { .authorized },
                            microphoneAllowed: { true },
                            openMicrophone: { _, _, _ in TrackedMicrophone() },
                            makeRecognizer: { _ in barAppleCalls += 1; return StubLiveEngine() },
                            makeRecorder: { UtteranceRecorder() },
                            perf: PerfTrace(file: self.makeTempRoot("n1-perf").appendingPathComponent("p.jsonl"), isEnabled: { false })
                        )
                        let listener = SpeechListener(settings: settings, voiceModel: store, environment: barEnv)
                        do {
                            try await listener.start(mode: .pushToTalk)
                        } catch SpeechListenerError.localModelNotReady {
                            // Expected when local model is not yet ready.
                        }
                        listener.stop()
                        XCTAssertEqual(barAppleCalls, 0, "N1: bar SpeechListener must NEVER create Apple recognizer after Model na Macu")
                    }
                }
            }
        }
    }

    /// Saved Cohere (`.best`) in an unfinished wizard: both "Użyj modelu" (installed) and "Pobierz i użyj"
    /// (not installed) save `localPushToTalk = true`, keep `.best`, download `.best` when missing, and advance to "Dalej".
    func testN2CohereUnfinishedWizardUseModelAndDownloadAndUseWork() async throws {
        for installed in [true, false] {
            let (_, defaults) = makeDefaults("n2-cohere-\(installed)")
            let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
            settings.voiceAccuracy = .best
            XCTAssertFalse(settings.isOnboardingFinished)
            XCTAssertFalse(settings.localPushToTalkWasChosen)

            let perms = StubPermissions()
            perms.states[.microphone] = .granted
            var downloadedKind: VoiceAccuracy?
            let store = makeModelStore(
                selection: .best,
                installed: installed,
                ready: false,
                downloader: { @Sendable kind, _, progress in
                    await MainActor.run { downloadedKind = kind }
                    progress(1.0)
                }
            )
            let controller = makeController(settings, initialPage: .microphone, permissions: perms, voiceModel: store)
            defer { controller.windowForTesting.close() }

            let voice = controller.voiceStateForTesting
            voice.select(.localModel)
            XCTAssertEqual(voice.effectiveLocalModel, .best)
            XCTAssertFalse(voice.canAdvanceDirectly)

            await voice.activateLocalModel()?.value
            await store.waitForPreparation()

            XCTAssertTrue(settings.localPushToTalkWasChosen, "N2 installed=\(installed): must save localPushToTalk")
            XCTAssertEqual(settings.voiceAccuracy, .best, "N2 installed=\(installed): must preserve Cohere")
            XCTAssertTrue(voice.isLocalSaved, "N2 installed=\(installed): must mark local saved")
            XCTAssertTrue(voice.canAdvanceDirectly, "N2 installed=\(installed): 'Dalej' must appear")
            if !installed {
                XCTAssertEqual(downloadedKind, .best, "N2: 'Pobierz i użyj' must download Cohere (.best)")
            }
        }
    }

    /// Trial shortcut gate is closed ONLY when the Step 7 window is really visible.
    /// Hiding the app, miniaturizing, ordering out, or closing cancels mic immediately and restores bar + ⌘D;
    /// returning the window re-arms the gate. Mic never opens while the window is hidden.
    func testN3TrialGateClosesOnHideMinimizeOrderOutAndReopensOnReturn() async throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let perms = StubPermissions()
        perms.states[.microphone] = .granted
        let store = makeModelStore(installed: true, ready: true)
        let rig = TrialVoiceRig()
        let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
        var barPresses = 0
        var barReleases = 0
        let gate = TrialShortcutGate(
            onBarPress: { barPresses += 1 },
            onBarRelease: { barReleases += 1 }
        )
        let controller = makeController(
            settings,
            initialPage: .trial,
            permissions: perms,
            voiceModel: store,
            trialVoiceSession: session,
            trialGate: gate
        )
        let window = controller.windowForTesting
        defer {
            NSApp.unhideWithoutActivation()
            window.close()
        }

        controller.show(startingAt: .trial)
        XCTAssertTrue(gate.isTrialOpen)
        XCTAssertTrue(gate.blocksBarVoice)

        // 1. Order out while shortcut is held -> cancels mic immediately, opens gate for bar & ⌘D.
        gate.hotKeyPressed()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
        window.orderOut(nil)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0, "N3: orderOut must close mic immediately")
        XCTAssertFalse(gate.isTrialOpen, "N3: gate must open on orderOut")
        XCTAssertFalse(gate.blocksBarVoice, "N3: ⌘D and bar mic must work on orderOut")
        gate.hotKeyReleased() // swallowed
        gate.hotKeyPressed()
        gate.hotKeyReleased()
        XCTAssertEqual(barPresses, 1, "N3: bar must receive shortcut while window is ordered out")
        XCTAssertEqual(barReleases, 1)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0, "N3: mic must never open for invisible window")

        // Return window -> gate re-arms.
        window.orderFront(nil)
        XCTAssertTrue(gate.isTrialOpen, "N3: gate must re-arm when window returns")
        XCTAssertTrue(gate.blocksBarVoice)

        // 2. Miniaturize while shortcut is held -> cancels mic immediately, opens gate.
        gate.hotKeyPressed()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
        NotificationCenter.default.post(name: NSWindow.willMiniaturizeNotification, object: window)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0, "N3: miniaturize must close mic immediately")
        XCTAssertFalse(gate.isTrialOpen, "N3: gate must open on miniaturize")
        XCTAssertFalse(gate.blocksBarVoice)
        gate.hotKeyReleased() // swallowed
        gate.hotKeyPressed()
        gate.hotKeyReleased()
        XCTAssertEqual(barPresses, 2)

        // Deminiaturize -> gate re-arms.
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertTrue(gate.isTrialOpen, "N3: gate must re-arm after deminiaturize")

        // 3. App hide -> cancels mic immediately, opens gate; unhide -> gate re-arms.
        gate.hotKeyPressed()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
        NotificationCenter.default.post(name: NSApplication.willHideNotification, object: NSApp)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0, "N3: app hide must close mic immediately")
        XCTAssertFalse(gate.isTrialOpen, "N3: gate must open when app hides")
        XCTAssertFalse(gate.blocksBarVoice)
        gate.hotKeyReleased() // swallowed
        gate.hotKeyPressed()
        gate.hotKeyReleased()
        XCTAssertEqual(barPresses, 3)

        NotificationCenter.default.post(name: NSApplication.didUnhideNotification, object: NSApp)
        XCTAssertTrue(gate.isTrialOpen, "N3: gate must re-arm when app unhides")
    }

    /// Audio input route change during trial retries reopening on the new input (up to 4 attempts);
    /// if all attempts fail, shows the exact localized PL/EN error message.
    func testN4AudioRouteChangeRetriesAndShowsClearErrorIfAllAttemptsFail() async throws {
        // Case 1: Transient failure (attempt 1 fails, attempt 2 succeeds) resumes recording cleanly.
        do {
            let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
            settings.localPushToTalk = true
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            var openedMics: [TrackedMicrophone] = []
            var openAttempts = 0
            var env = rig.makeEnvironment()
            env.openMicrophone = { _, _ in
                openAttempts += 1
                if openAttempts == 2 {
                    throw SpeechListenerError.noInputDevice // transient failure on 1st retry
                }
                let mic = TrackedMicrophone()
                openedMics.append(mic)
                return mic
            }

            let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: env)
            var errors: [String] = []
            var transcripts: [String] = []
            session.onError = { errors.append($0) }
            session.onTranscript = { transcripts.append($0) }

            session.press(engine: .localModel)
            XCTAssertEqual(session.phase, .recording)
            XCTAssertEqual(openedMics.count, 1)
            let firstMic = openedMics[0]

            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: firstMic.notificationSource)
            // The retry comes when a busy machine gets to it: wait for the new microphone, not for a fixed time.
            try await eventually { openedMics.count == 2 && session.phase == .recording }

            XCTAssertFalse(firstMic.isRunning, "N4: old microphone must be closed")
            XCTAssertEqual(session.phase, .recording, "N4: recording must resume on new input after retry")
            XCTAssertEqual(openedMics.count, 2, "N4: must reopen new microphone")
            let secondMic = try XCTUnwrap(openedMics.dropFirst().first, "N4: must reopen new microphone")
            XCTAssertTrue(secondMic.isRunning)
            XCTAssertTrue(errors.isEmpty, "N4: transient route change must not emit error, got \(errors)")

            session.release()
            try await eventually { !transcripts.isEmpty }
            XCTAssertFalse(secondMic.isRunning)
            XCTAssertEqual(transcripts, ["Pokaż komendy"])
        }

        // Case 1b: Transient route change on Apple Speech re-attaches live recognizer to new sink.
        do {
            let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
            settings.setAppleSpeechConsent(.granted)
            settings.voiceAccuracy = .appleOnly
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            var openedMics: [TrackedMicrophone] = []
            var env = rig.makeEnvironment()
            env.openMicrophone = { _, _ in
                let mic = TrackedMicrophone()
                openedMics.append(mic)
                return mic
            }

            let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: env)
            session.press(engine: .appleSpeech)
            try await eventually { rig.activeAppleEngines.first?.attachedCount == 1 }
            XCTAssertEqual(rig.activeAppleEngines.first?.attachedCount, 1)

            let firstMic = try XCTUnwrap(openedMics.first)
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: firstMic.notificationSource)
            try await eventually { openedMics.count == 2 && rig.activeAppleEngines.first?.attachedCount == 2 }
            XCTAssertEqual(session.phase, .recording)
            XCTAssertEqual(openedMics.count, 2)
            XCTAssertEqual(rig.activeAppleEngines.first?.attachedCount, 2, "N4: Apple recognizer must re-attach after route change")
            let secondMic = try XCTUnwrap(openedMics.dropFirst().first)
            session.cancel()
            XCTAssertFalse(secondMic.isRunning)
        }

        // Case 2: All 4 reopen attempts fail -> exact localized error in PL and EN.
        for (language, expectedError) in [
            (InterfaceLanguage.polish, "Zmieniło się wejście dźwięku. Spróbuj jeszcze raz."),
            (InterfaceLanguage.english, "The audio input changed. Try again."),
        ] {
            let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
            settings.localPushToTalk = true
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            var openedFirst: TrackedMicrophone?
            var retryFailures = 0
            var env = rig.makeEnvironment()
            env.openMicrophone = { _, _ in
                if openedFirst == nil {
                    let mic = TrackedMicrophone()
                    openedFirst = mic
                    return mic
                }
                retryFailures += 1
                throw SpeechListenerError.noInputDevice
            }

            let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: env)
            var errors: [String] = []
            session.onError = { errors.append($0) }

            session.press(engine: .localModel)
            let first = try XCTUnwrap(openedFirst)
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: first.notificationSource)
            // Wait for the message itself: the four attempts can take much longer on a busy machine.
            let deadline = Date().addingTimeInterval(10)
            while errors.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }

            XCTAssertEqual(retryFailures, 4, "N4: must try reopening 4 times before failing")
            XCTAssertEqual(session.phase, .idle)
            XCTAssertFalse(first.isRunning)
            XCTAssertEqual(errors, [expectedError], "N4: wrong error message for \(language)")
        }
    }

    /// The 0.4 s primary-button settle cooldown also restarts whenever the primary button changes meaning
    /// within the same step (e.g. "Wyślij" -> "Zaczynamy"), so a double-click or fast second click never confirms two decisions.
    func testN5PrimaryButtonRoleChangeRestartsSettleCooldownAcrossSteps() async throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        _ = settings.skipAI()
        let controller = makeController(settings, initialPage: .microphone)
        let window = controller.windowForTesting
        defer { window.close() }

        // The test moves the clock itself, so a busy machine can't stretch 150 ms past the 0.4 s cooldown.
        var clock: TimeInterval = 100
        controller.pagerForTesting.now = { clock }
        controller.show(startingAt: .microphone)
        controller.pagerForTesting.next()
        var finishCount = 0
        controller.onFinish = { finishCount += 1 }
        try await settle(window, milliseconds: 550)
        clock += 1

        controller.trialStateForTesting.inputText = "Pokaż komendy"
        try await settle(window, milliseconds: 150)

        let buttonX = window.contentView!.bounds.width - 60
        func clickButton(clickCount: Int) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(
                    with: type,
                    location: NSPoint(x: buttonX, y: 33),
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: clickCount,
                    pressure: 1
                )!
                window.sendEvent(event)
            }
        }

        // 1st click submits "Wyślij" -> button becomes "Zaczynamy".
        clickButton(clickCount: 1)
        try await settle(window, milliseconds: 150)
        XCTAssertTrue(controller.trialStateForTesting.hasSucceeded, "first click must submit command")
        XCTAssertEqual(finishCount, 0)

        // 2nd click 150 ms later (double-click on the same spot) MUST NOT finish the wizard!
        clock += 0.15
        clickButton(clickCount: 2)
        try await settle(window, milliseconds: 100)
        XCTAssertEqual(finishCount, 0, "N5: double-click 150 ms after Send -> Let's go must NOT finish wizard")
        XCTAssertTrue(window.isVisible, "N5: window must remain visible so user sees the commands list")

        // After 0.4 s has elapsed, a deliberate fresh click finishes cleanly.
        clock += 0.35
        clickButton(clickCount: 1)
        try await settle(window, milliseconds: 100)
        XCTAssertEqual(finishCount, 1, "N5: deliberate click after 0.4 s cooldown must finish wizard")

        // Verify role-change 0.4 s settle window works on EVERY step with dynamic primary button meaning.
        let pager = OnboardingPager(page: .ai)
        var now: TimeInterval = 10.0
        pager.now = { now }
        for (page, initialRole, nextRole) in [
            (OnboardingPage.ai, "ai.connect", "ai.next"),
            (.screen, "screen.grant", "screen.next"),
            (.clicking, "clicking.grant", "clicking.next"),
            (.microphone, "mic.local_request", "mic.next"),
            (.trial, "trial.send", "trial.finish"),
        ] {
            pager.go(to: page)
            now += 1.0
            pager.notePrimaryActionRole(initialRole)
            XCTAssertTrue(pager.acceptsPrimaryAction(nil), "N5: initial role on \(page) should be actionable after settle")
            pager.notePrimaryActionRole(nextRole)
            XCTAssertFalse(pager.acceptsPrimaryAction(nil), "N5: role change on \(page) must restart 0.4 s cooldown")
            now += 0.39
            XCTAssertFalse(pager.acceptsPrimaryAction(nil), "N5: still blocked at 0.39 s on \(page)")
            now += 0.02
            XCTAssertTrue(pager.acceptsPrimaryAction(nil), "N5: allowed at 0.41 s on \(page)")
        }
    }

    /// Non-silent error feedback, short/unvoiced noise rejection,
    /// gate resetAll not touching bar capture, deinit ending Apple engine, and capturing flag.
    func testMinorTrialVoiceFeedbackShortNoiseDeinitAndCapturingFlag() async throws {
        // Minor 1: timedOut / notReady / audioUnavailable / empty text / failed all show localized feedback (never silent, never raw English).
        for outcome in [ModelTranscriptOutcome.timedOut, .notReady, .audioUnavailable, .text(""), .failed("local decoding failed")] {
            let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
            settings.localPushToTalk = true
            let perms = StubPermissions()
            perms.states[.microphone] = .granted
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            rig.immediateLocalOutcome = outcome
            let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
            let controller = makeController(settings, initialPage: .trial, permissions: perms, voiceModel: store, trialVoiceSession: session)
            defer { controller.windowForTesting.close() }

            controller.trialStateForTesting.pressVoice()
            controller.trialStateForTesting.releaseVoice()
            try await eventually { controller.trialStateForTesting.voiceError != nil }

            let error = try XCTUnwrap(controller.trialStateForTesting.voiceError, "Minor 1: \(outcome) must not fail silently")
            XCTAssertFalse(error.contains("local decoding failed"), "Minor 1: must never leak raw English error")
        }

        // Minor 2: very short (< 0.2 s) or unvoiced press does not invoke local decoder.
        do {
            let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
            settings.localPushToTalk = true
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            var transcribeCalls = 0
            var env = rig.makeEnvironment()
            env.makeRecorder = {
                let rec = UtteranceRecorder()
                if let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
                   let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800), // 0.05 s
                   let data = pcm.floatChannelData {
                    pcm.frameLength = 800
                    for i in 0..<800 { data[0][i] = 0.01 }
                    rec.record(pcm, voicedFrameOffsets: [])
                }
                return rec
            }
            env.transcribeLocal = { _, _ in
                transcribeCalls += 1
                return .text("halucynacja")
            }
            let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: env)
            var errorText: String?
            session.onError = { errorText = $0 }
            session.press(engine: .localModel)
            session.release()
            try await eventually { errorText != nil }
            XCTAssertEqual(transcribeCalls, 0, "Minor 2: < 0.2 s unvoiced noise must never reach local decoder")
            XCTAssertNotNil(errorText)
        }

        // Minor 4: TrialShortcutGate.resetAll() does not call onCancelBarCaptureAndResetPTT when no trial is open.
        do {
            var cancelBarCalls = 0
            let gate = TrialShortcutGate(onCancelBarCaptureAndResetPTT: { cancelBarCalls += 1 })
            gate.hotKeyPressed() // bar owns key
            gate.resetAll()
            XCTAssertEqual(cancelBarCalls, 0, "Minor 4: resetAll must not trigger extra bar cancel/TTS stop")
            XCTAssertEqual(gate.keyOwner, .none)
        }

        // Minor 6: Deallocating TrialVoiceSession while Apple Speech is active ends the Apple engine synchronously.
        do {
            let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
            settings.setAppleSpeechConsent(.granted)
            settings.voiceAccuracy = .appleOnly
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            var session: TrialVoiceSession? = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
            session?.press(engine: .appleSpeech)
            try await eventually { rig.activeAppleEngines.count == 1 }
            XCTAssertEqual(rig.activeAppleEngines.count, 1)
            session = nil
            XCTAssertEqual(rig.currentlyOpenMicrophones, 0)
            XCTAssertEqual(rig.activeAppleEngines.map(\.endCount), [1], "Minor 6: deinit must end Apple recognizer")
        }

        // Minor 7: TrialVoiceSession cancels MicrophoneCheck and sets voiceModel.capturing while recording.
        do {
            let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
            settings.localPushToTalk = true
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            var micCheckCancels = 0
            var env = rig.makeEnvironment()
            env.cancelMicrophoneCheck = { micCheckCancels += 1 }
            let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: env)
            XCTAssertFalse(store.capturing)
            session.press(engine: .localModel)
            XCTAssertEqual(micCheckCancels, 1, "Minor 7: press must cancel any running MicrophoneCheck")
            XCTAssertTrue(store.capturing, "Minor 7: voiceModel.capturing must be true while trial is recording")
            session.cancel()
            XCTAssertFalse(store.capturing, "Minor 7: voiceModel.capturing must clear on cancel")
        }
    }

    func testTrialSessionDetectsSteadyLoudVoiceFromFirstBuffer() async throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let store = makeModelStore(installed: true, ready: true)
        let rig = TrialVoiceRig()
        var capturedSink: SpeechAudioSink?
        var transcribeCalls = 0
        var env = rig.makeEnvironment()
        env.makeRecorder = { UtteranceRecorder() }
        env.openMicrophone = { _, sink in
            capturedSink = sink
            return TrackedMicrophone()
        }
        env.transcribeLocal = { _, _ in
            transcribeCalls += 1
            return .text("Pokaż komendy")
        }

        let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: env)
        var transcripts: [String] = []
        var errors: [String] = []
        session.onTranscript = { transcripts.append($0) }
        session.onError = { errors.append($0) }

        session.press(engine: .localModel)
        let sink = try XCTUnwrap(capturedSink)
        let buffer = try Self.makeToneBuffer(amplitude: 0.25)
        for _ in 0..<10 { sink.consume(buffer) }
        session.release()
        try await eventually { session.phase == .idle }

        XCTAssertEqual(transcribeCalls, 1, "steady loud speech from the first buffer must reach transcribeLocal")
        XCTAssertEqual(transcripts, ["Pokaż komendy"])
        XCTAssertTrue(errors.isEmpty, "unexpected errors: \(errors)")
    }

    func testTrialSessionRejectsSilenceAndQuietSteadyNoiseAsNoSpeech() async throws {
        for amplitude in [Float(0), 0.005] {
            let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
            settings.voiceAccuracy = .parakeetV3
            settings.localPushToTalk = true
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            var capturedSink: SpeechAudioSink?
            var transcribeCalls = 0
            var env = rig.makeEnvironment()
            env.makeRecorder = { UtteranceRecorder() }
            env.openMicrophone = { _, sink in
                capturedSink = sink
                return TrackedMicrophone()
            }
            env.transcribeLocal = { _, _ in
                transcribeCalls += 1
                return .text("halucynacja")
            }

            let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: env)
            var transcripts: [String] = []
            var errors: [String] = []
            session.onTranscript = { transcripts.append($0) }
            session.onError = { errors.append($0) }

            session.press(engine: .localModel)
            let sink = try XCTUnwrap(capturedSink)
            let buffer = try Self.makeToneBuffer(amplitude: amplitude)
            for _ in 0..<10 { sink.consume(buffer) }
            session.release()
            try await eventually { session.phase == .idle }

            XCTAssertEqual(transcribeCalls, 0, "amplitude \(amplitude) must not invoke transcribeLocal")
            XCTAssertTrue(transcripts.isEmpty)
            XCTAssertEqual(errors, [L10n.tr("onboarding.trial.voice_error.no_speech")])
        }
    }

    private static func makeToneBuffer(amplitude: Float, seconds: Double = 0.1) throws -> AVAudioPCMBuffer {
        let sampleRate = 16_000.0
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false))
        let frames = AVAudioFrameCount((sampleRate * seconds).rounded())
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let data = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<Int(frames) {
            data[i] = amplitude * sin(Float(i) * 0.1)
        }
        return buffer
    }

    // MARK: - Regressions (occlusion, microphone status, keyboard/duration limits, double-Esc, synthetic Esc)

    func testOccludedWizardClosesTrialGateCancelsHeldShortcutAndReopensWhenUncovered() async throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let perms = StubPermissions()
        perms.states[.microphone] = .granted
        let store = makeModelStore(installed: true, ready: true)
        let rig = TrialVoiceRig()
        let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
        var barPresses = 0
        var barReleases = 0
        let gate = TrialShortcutGate(
            onBarPress: { barPresses += 1 },
            onBarRelease: { barReleases += 1 }
        )
        var notOccluded = true
        let controller = makeController(
            settings,
            initialPage: .trial,
            permissions: perms,
            voiceModel: store,
            trialVoiceSession: session,
            trialGate: gate,
            isWindowNotOccluded: { _ in notOccluded }
        )
        let window = controller.windowForTesting
        defer { window.close() }

        controller.show(startingAt: .trial)
        XCTAssertTrue(gate.isTrialOpen)

        gate.hotKeyPressed()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)

        // Occlude the wizard window behind another application.
        notOccluded = false
        controller.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))

        XCTAssertFalse(gate.isTrialOpen, "occluded Step 7 window must close the trial gate")
        XCTAssertFalse(gate.blocksBarVoice, "occluded Step 7 window must not block ⌘D or bar mic")
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0, "occlusion must immediately cancel held trial recording")
        XCTAssertEqual(session.phase, .idle)

        // Releasing the previously held key triggers neither the bar nor the wizard.
        gate.hotKeyReleased()
        XCTAssertEqual(barPresses, 0)
        XCTAssertEqual(barReleases, 0)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)

        // Next hold works normally in the command bar.
        gate.hotKeyPressed()
        gate.hotKeyReleased()
        XCTAssertEqual(barPresses, 1)
        XCTAssertEqual(barReleases, 1)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)

        // Uncovering the wizard window reopens the trial gate and routes shortcuts back to Step 7.
        notOccluded = true
        controller.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
        XCTAssertTrue(gate.isTrialOpen, "uncovered Step 7 window must reopen the trial gate")
        XCTAssertTrue(gate.blocksBarVoice)

        gate.hotKeyPressed()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
        XCTAssertEqual(barPresses, 1)
        gate.hotKeyReleased()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)
    }

    func testFirstShowOnTrialWithDelayedOcclusionActivatesGateImmediately() async throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let perms = StubPermissions()
        perms.states[.microphone] = .granted
        let store = makeModelStore(installed: true, ready: true)
        let rig = TrialVoiceRig()
        let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
        var barPresses = 0
        let gate = TrialShortcutGate(onBarPress: { barPresses += 1 })

        // Simulate macOS WindowServer reporting occlusionState.visible == false until after show().
        var notOccluded = false
        let controller = makeController(
            settings,
            initialPage: .trial,
            permissions: perms,
            voiceModel: store,
            trialVoiceSession: session,
            trialGate: gate,
            isWindowNotOccluded: { _ in notOccluded }
        )
        let window = controller.windowForTesting
        defer { window.close() }

        controller.show(startingAt: .trial)
        XCTAssertTrue(gate.isTrialOpen, "shortcut must work immediately on first show before macOS posts occlusion")
        gate.hotKeyPressed()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
        XCTAssertEqual(barPresses, 0)
        gate.hotKeyReleased()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)

        // Delayed visible occlusion arrives: gate stays open.
        notOccluded = true
        controller.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
        XCTAssertTrue(gate.isTrialOpen)

        // Later covered: gate closes.
        notOccluded = false
        controller.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
        XCTAssertFalse(gate.isTrialOpen)
    }

    /// A window that comes up behind another app's window never changes from hidden to visible, so macOS reports nothing.
    func testAWindowNeverReportedAsVisibleGivesUpTheShortcutAndTheMicrophone() async throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let perms = StubPermissions()
        perms.states[.microphone] = .granted
        let store = makeModelStore(installed: true, ready: true)
        let rig = TrialVoiceRig()
        let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
        var barPresses = 0
        let gate = TrialShortcutGate(onBarPress: { barPresses += 1 })
        var notOccluded = false
        let controller = makeController(settings, initialPage: .trial, permissions: perms, voiceModel: store, trialVoiceSession: session,
                                        trialGate: gate, isWindowNotOccluded: { _ in notOccluded },
                                        occlusionReportDelay: .milliseconds(80))
        let window = controller.windowForTesting
        defer { window.close() }

        controller.show(startingAt: .trial)
        XCTAssertTrue(gate.isTrialOpen, "macOS may still be about to report it")
        gate.hotKeyPressed()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
        try await eventually { !gate.isTrialOpen }
        XCTAssertFalse(gate.blocksBarVoice)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0, "nobody sees that it listens")
        gate.hotKeyReleased()
        XCTAssertEqual(barPresses, 0, "a key pressed for the setup starts nothing in the bar")
        gate.hotKeyPressed()
        gate.hotKeyReleased()
        XCTAssertEqual(barPresses, 1, "the bar gets the shortcut")
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)

        notOccluded = true
        controller.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
        XCTAssertTrue(gate.isTrialOpen, "uncovered")
    }

    func testAdvancingToTrialStepWithDelayedOcclusionWorksImmediatelyButRespectsKnownOcclusion() async throws {
        // Case A: Opened on Step 6 while macOS hasn't reported occlusion yet -> advancing to Step 7 activates gate immediately.
        do {
            let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
            settings.voiceAccuracy = .parakeetV3
            settings.localPushToTalk = true
            let perms = StubPermissions()
            perms.states[.microphone] = .granted
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
            let gate = TrialShortcutGate()
            let controller = makeController(
                settings,
                initialPage: .microphone,
                permissions: perms,
                voiceModel: store,
                trialVoiceSession: session,
                trialGate: gate,
                isWindowNotOccluded: { _ in false }
            )
            defer { controller.windowForTesting.close() }

            controller.show(startingAt: .microphone)
            controller.pagerForTesting.next()
            XCTAssertEqual(controller.pagerForTesting.page, .trial)
            XCTAssertTrue(gate.isTrialOpen, "Step 6 -> Step 7 must activate gate immediately when occlusion is not yet reported")
            gate.hotKeyPressed()
            XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
            gate.hotKeyReleased()
            XCTAssertEqual(rig.currentlyOpenMicrophones, 0)
        }

        // Case B: Step 6 already received an occluded notification -> advancing to Step 7 must NOT hijack shortcut.
        do {
            let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
            settings.voiceAccuracy = .parakeetV3
            settings.localPushToTalk = true
            let perms = StubPermissions()
            perms.states[.microphone] = .granted
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
            var barPresses = 0
            let gate = TrialShortcutGate(onBarPress: { barPresses += 1 })
            let controller = makeController(
                settings,
                initialPage: .microphone,
                permissions: perms,
                voiceModel: store,
                trialVoiceSession: session,
                trialGate: gate,
                isWindowNotOccluded: { _ in false }
            )
            let window = controller.windowForTesting
            defer { window.close() }

            controller.show(startingAt: .microphone)
            controller.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
            controller.pagerForTesting.next()
            XCTAssertFalse(gate.isTrialOpen, "already-occluded window must not take shortcut on Step 7")
            gate.hotKeyPressed()
            gate.hotKeyReleased()
            XCTAssertEqual(barPresses, 1)
            XCTAssertEqual(rig.currentlyOpenMicrophones, 0)
        }
    }

    func testReturningFromAnotherSpaceReopensTrialGateImmediatelyAndClosesWhenLeaving() async throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let perms = StubPermissions()
        perms.states[.microphone] = .granted
        let store = makeModelStore(installed: true, ready: true)
        let rig = TrialVoiceRig()
        let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
        let gate = TrialShortcutGate()
        let spaceCenter = NotificationCenter()
        var notOccluded = true
        let controller = makeController(
            settings,
            initialPage: .trial,
            permissions: perms,
            voiceModel: store,
            trialVoiceSession: session,
            trialGate: gate,
            isWindowNotOccluded: { _ in notOccluded },
            workspaceNotificationCenter: spaceCenter
        )
        let window = controller.windowForTesting
        defer { window.close() }

        controller.show(startingAt: .trial)
        XCTAssertTrue(gate.isTrialOpen)

        // Leave to another Space while holding shortcut: cancels mic and closes gate.
        gate.hotKeyPressed()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
        notOccluded = false
        controller.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
        spaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertFalse(gate.isTrialOpen)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)
        gate.hotKeyReleased()

        // Return to the wizard's Space: even if windowDidBecomeKey arrives before occlusionState catches up,
        // shortcut works right away; and when activeSpaceDidChange + visible occlusion arrive, gate is open.
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        XCTAssertTrue(gate.isTrialOpen, "returning focus to wizard after space switch must reopen gate immediately")
        gate.hotKeyPressed()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
        gate.hotKeyReleased()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)

        // Leave again and return via space notification + occlusion becoming visible (without key focus).
        notOccluded = false
        controller.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
        XCTAssertFalse(gate.isTrialOpen)

        notOccluded = true
        spaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertTrue(gate.isTrialOpen, "returning to Space with visible window must reopen gate via space change")
    }

    func testStatusItemShowsTrialMicrophoneAndStopMenuEndsTrial() throws {
        let (_, defaults) = makeDefaults("status-item-trial-mic")
        let settings = makeSettings(defaults, language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let perms = StubPermissions()
        perms.states[.microphone] = .granted
        let store = makeModelStore(installed: true, ready: true)
        let rig = TrialVoiceRig()
        let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
        let gate = TrialShortcutGate()
        let controller = makeController(
            settings,
            initialPage: .trial,
            permissions: perms,
            voiceModel: store,
            trialVoiceSession: session,
            trialGate: gate,
            isWindowNotOccluded: { _ in true }
        )
        defer { controller.windowForTesting.close() }
        controller.show(startingAt: .trial)

        let panelModel = CommandPanelModel(modelID: settings.barModelID)
        let studio = GlideStudioMode(defaults: defaults)
        var barStopCalls = 0
        let statusItem = StatusItemController(
            settings: settings,
            hotKeyName: "⌃⌥Space",
            onShowPanel: {},
            onStopTask: {
                _ = controller.cancelTrialVoiceIfActive()
                barStopCalls += 1
            },
            onNewConversation: {},
            onSettings: {},
            onSetup: {},
            onQuit: {},
            studioMode: studio
        )
        defer { statusItem.removeStatusItemForTesting() }

        let indicator = ActiveMicrophoneIndicator()
        var cancellables = Set<AnyCancellable>()
        indicator.observeBar(panelModel.$isListening.eraseToAnyPublisher())
        indicator.observeTrial(controller.trialMicrophoneListeningPublisher)
        indicator.$isListening
            .removeDuplicates()
            .sink { statusItem.setListening($0) }
            .store(in: &cancellables)

        let menu = try XCTUnwrap(statusItem.menuForTesting)
        func item(_ title: String) -> NSMenuItem? { menu.items.first { $0.title == title } }

        // At rest: microphone off, Stop disabled.
        XCTAssertNotNil(item("Mikrofon wyłączony"))
        XCTAssertNil(item("Mikrofon słucha"))
        XCTAssertEqual(item("Zatrzymaj zadanie")?.isEnabled, false)

        // Start trial microphone (via Space/keyboard): status icon and menu immediately show active mic, Stop enabled.
        controller.trialStateForTesting.toggleVoiceFromKeyboard()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
        XCTAssertTrue(indicator.isListening)
        XCTAssertNotNil(item("Mikrofon słucha"), "status menu must show microphone active during Step 7 trial")
        XCTAssertNil(item("Mikrofon wyłączony"), "'Mikrofon wyłączony' must never appear while trial mic is active")
        XCTAssertEqual(statusItem.buttonToolTipForTesting, "Mikrofon słucha")
        XCTAssertEqual(item("Zatrzymaj zadanie")?.isEnabled, true)

        // Clicking Stop in the status menu ends the trial session and resets the indicator.
        let stopIndex = try XCTUnwrap(menu.items.firstIndex { $0.title == "Zatrzymaj zadanie" })
        menu.performActionForItem(at: stopIndex)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)
        XCTAssertFalse(indicator.isListening)
        XCTAssertNotNil(item("Mikrofon wyłączony"))
        XCTAssertEqual(item("Zatrzymaj zadanie")?.isEnabled, false)
        XCTAssertEqual(barStopCalls, 1)

        // Verify bar listening still feeds the exact same single source of truth.
        panelModel.isListening = true
        XCTAssertTrue(indicator.isListening)
        XCTAssertNotNil(item("Mikrofon słucha"))
        panelModel.isListening = false
        XCTAssertFalse(indicator.isListening)
        XCTAssertNotNil(item("Mikrofon wyłączony"))
    }

    func testTrialSessionEnforcesHardMaxDurationLimitAndTranscribesForBothEngines() async throws {
        // The model on the Mac gets the last `maxSeconds` at most: whoever speaks from the start to the limit still has to
        // fit in, or everything said is lost.
        let defaultStore = makeModelStore(installed: true, ready: true)
        let limit = TrialVoiceEnvironment.live(voiceModel: defaultStore).maxRecordingDuration
        func isHeard(seconds: Int) throws -> Bool {
            let recorder = UtteranceRecorder()
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
            for _ in 0..<seconds {
                let second = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
                second.frameLength = 16_000
                for frame in 0..<16_000 { second.floatChannelData?[0][frame] = 0.25 * sin(Float(frame) * 0.1) }
                recorder.record(second, voicedFrameOffsets: [0])
            }
            return recorder.takeUtterance() != nil
        }
        XCTAssertTrue(try isHeard(seconds: Int(limit.components.seconds) + 1), "also when the microphone closes a second late")
        XCTAssertFalse(try isHeard(seconds: Int(limit.components.seconds) + 3), "why the limit isn't longer")

        // 1. Local model: timer exists ONLY during recording; at limit, mic closes and audio is transcribed like release().
        do {
            let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
            settings.voiceAccuracy = .parakeetV3
            settings.localPushToTalk = true
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            rig.immediateLocalOutcome = .text("Pokaż komendy")
            var env = rig.makeEnvironment()
            env.maxRecordingDuration = .milliseconds(60)

            let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: env)
            var transcripts: [String] = []
            session.onTranscript = { transcripts.append($0) }

            XCTAssertFalse(session.hasActiveMaxDurationTimerForTesting, "no timer at rest")
            session.press(engine: .localModel)
            XCTAssertEqual(session.phase, .recording)
            XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
            XCTAssertTrue(session.hasActiveMaxDurationTimerForTesting, "timer must run while recording")

            // The limit and the transcript come when a busy machine gets to them.
            try await eventually { session.phase == .idle && !transcripts.isEmpty }

            XCTAssertEqual(rig.currentlyOpenMicrophones, 0, "local mic must close automatically at hard limit")
            XCTAssertEqual(session.phase, .idle)
            XCTAssertFalse(session.hasActiveMaxDurationTimerForTesting, "timer must not persist after limit")
            XCTAssertEqual(transcripts, ["Pokaż komendy"], "local recording must transcribe what it heard at limit")
        }

        // 2. Apple Speech: timer exists ONLY during recording; at limit, mic and engine close and live text is delivered.
        do {
            let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
            settings.setAppleSpeechConsent(.granted)
            settings.voiceAccuracy = .appleOnly
            let store = makeModelStore(installed: true, ready: true)
            let rig = TrialVoiceRig()
            var env = rig.makeEnvironment()
            // Long enough for the text below to come first, also on a busy machine.
            env.maxRecordingDuration = .milliseconds(400)

            let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: env)
            var transcripts: [String] = []
            session.onTranscript = { transcripts.append($0) }

            XCTAssertFalse(session.hasActiveMaxDurationTimerForTesting, "no timer at rest")
            session.press(engine: .appleSpeech)
            XCTAssertTrue(session.hasActiveMaxDurationTimerForTesting)
            try await eventually { rig.activeAppleEngines.first?.onText != nil }
            rig.activeAppleEngines.first?.onText?("Pokaż komendy")

            try await eventually { session.phase == .idle && !transcripts.isEmpty }

            XCTAssertEqual(rig.currentlyOpenMicrophones, 0, "Apple mic must close automatically at hard limit")
            XCTAssertEqual(rig.activeAppleEngines.map(\.endCount), [1], "Apple engine must end at hard limit")
            XCTAssertEqual(session.phase, .idle)
            XCTAssertFalse(session.hasActiveMaxDurationTimerForTesting, "timer must not persist after limit")
            XCTAssertEqual(transcripts, ["Pokaż komendy"], "Apple recording must deliver what it heard at limit")
        }
    }

    func testDoubleEscapeInFocusedTrialDoesNotStopBusyAgentTask() throws {
        // Direct logic check used by AppDelegate.activity.onDoubleEscape.
        XCTAssertTrue(AppDelegate.shouldIgnoreGlobalDoubleEscape(isTrialOpen: true, isWindowKey: true))
        XCTAssertFalse(AppDelegate.shouldIgnoreGlobalDoubleEscape(isTrialOpen: true, isWindowKey: false))
        XCTAssertFalse(AppDelegate.shouldIgnoreGlobalDoubleEscape(isTrialOpen: false, isWindowKey: true))
        XCTAssertFalse(AppDelegate.shouldIgnoreGlobalDoubleEscape(isTrialOpen: false, isWindowKey: false))

        // Verify AppDelegate.swift actually uses this guard in activity.onDoubleEscape and wires ActiveMicrophoneIndicator.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let appDelegateSource = try String(contentsOf: root.appendingPathComponent("Sources/Glide/App/AppDelegate.swift"), encoding: .utf8)
        XCTAssertTrue(appDelegateSource.contains("Self.shouldIgnoreGlobalDoubleEscape(isTrialOpen: onboarding.isTrialOpen, isWindowKey: onboarding.isWindowKey)"))
        XCTAssertTrue(appDelegateSource.contains("microphoneIndicator.observeTrial(controller.trialMicrophoneListeningPublisher)"))
        XCTAssertTrue(appDelegateSource.contains("onStopTask: { [weak self] in self?.stopFromStatusMenu() }"))
    }

    func testKeyboardStartedTrialStopsOnWindowResignKeyWhileGlobalShortcutContinues() async throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let perms = StubPermissions()
        perms.states[.microphone] = .granted
        let store = makeModelStore(installed: true, ready: true)
        let rig = TrialVoiceRig()
        let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: rig.makeEnvironment())
        let gate = TrialShortcutGate()
        let controller = makeController(
            settings,
            initialPage: .trial,
            permissions: perms,
            voiceModel: store,
            trialVoiceSession: session,
            trialGate: gate
        )
        let window = controller.windowForTesting
        defer { window.close() }

        controller.show(startingAt: .trial)

        // Starting via Space / VoiceOver must stop when the wizard loses keyboard focus.
        controller.trialStateForTesting.toggleVoiceFromKeyboard()
        XCTAssertEqual(session.phase, .recording)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)

        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertEqual(session.phase, .idle, "keyboard-started trial must stop when window resigns key")
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)

        // The second Space closed the microphone already: what was said is still written, also after a quick ⌘Tab.
        rig.immediateLocalOutcome = nil
        controller.trialStateForTesting.toggleVoiceFromKeyboard()
        controller.trialStateForTesting.toggleVoiceFromKeyboard()
        XCTAssertEqual(session.phase, .decoding)
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        try await eventually { !rig.pendingLocalDecodes.isEmpty }
        rig.pendingLocalDecodes.removeFirst().resume(.text("Pokaż komendy"))
        try await eventually { session.phase == .idle }
        XCTAssertNotNil(controller.trialStateForTesting.outcome, "it was heard and answered")
        rig.immediateLocalOutcome = .text("Pokaż komendy")

        // Holding the global shortcut while the wizard stays visible must keep working even when not key.
        gate.hotKeyPressed()
        XCTAssertEqual(session.phase, .recording)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertEqual(session.phase, .recording, "global shortcut hold must continue across resignKey while visible")
        XCTAssertEqual(rig.currentlyOpenMicrophones, 1)
        gate.hotKeyReleased()
        XCTAssertEqual(rig.currentlyOpenMicrophones, 0)
    }

    func testSyntheticAgentEscapeNeverClosesOnboardingWindow() async throws {
        let settings = makeSettings(language: .polish, voiceLocale: "pl-PL")
        let controller = makeController(settings, initialPage: .presence)
        let window = controller.windowForTesting
        defer { window.close() }

        controller.show(startingAt: .presence)
        XCTAssertTrue(window.isVisible)

        let cgSynthetic = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        cgSynthetic.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.eventTag)
        let syntheticEsc = try XCTUnwrap(NSEvent(cgEvent: cgSynthetic))
        XCTAssertTrue(UISyntheticInputFilter.isSynthetic(syntheticEsc))

        window.sendEvent(syntheticEsc)
        XCTAssertTrue(window.isVisible, "synthetic agent Esc sent via sendEvent must never close onboarding")

        _ = window.performKeyEquivalent(with: syntheticEsc)
        XCTAssertTrue(window.isVisible, "synthetic agent Esc sent via performKeyEquivalent must never close onboarding")

        // Real user Esc still closes the wizard normally.
        let cgReal = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        let realEsc = try XCTUnwrap(NSEvent(cgEvent: cgReal))
        XCTAssertFalse(UISyntheticInputFilter.isSynthetic(realEsc))
        window.sendEvent(realEsc)
        XCTAssertFalse(window.isVisible, "real user Esc must still close onboarding")
    }

    // MARK: - Pictures (PL & EN across all states)

    func testRenderEvidenceScreenshotsForTicket09WhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["HG_ONB_EVIDENCE_09"], !path.isEmpty else {
            throw XCTSkip("manual evidence capture (set HG_ONB_EVIDENCE_09)")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        func save(_ window: NSWindow, _ name: String) {
            let result = window.uiDebugSnapshot(to: folder.appendingPathComponent("\(name).png"))
            XCTAssertTrue(result.hasPrefix("window "), result)
        }

        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            // 1. Step 6: default (nothing selected yet)
            do {
                let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
                let controller = makeController(settings, initialPage: .microphone)
                defer { controller.windowForTesting.close() }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step6-initial-\(code)")
            }

            // 2. Step 6: Model na Macu selected & downloading (mic granted)
            do {
                let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
                settings.voiceAccuracy = .parakeetV3
                settings.localPushToTalk = true
                let permissions = StubPermissions()
                permissions.states[.microphone] = .granted
                let gate = AsyncStream<Void>.makeStream()
                let store = makeModelStore(installed: false, ready: false, downloader: { @Sendable _, _, progress in
                    progress(0.45)
                    for await _ in gate.stream { break }
                })
                store.prepare(allowDownload: true)
                let controller = makeController(settings, initialPage: .microphone, permissions: permissions, voiceModel: store)
                defer {
                    gate.continuation.finish()
                    store.cancelPreparation()
                    controller.windowForTesting.close()
                }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step6-local-downloading-\(code)")
            }

            // 3. Step 6: Apple Speech separate Hyperglide consent card
            do {
                let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
                let controller = makeController(settings, initialPage: .microphone)
                controller.voiceStateForTesting.select(.appleSpeech)
                defer { controller.windowForTesting.close() }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step6-apple-consent-\(code)")
            }

            // 4. Step 6: Microphone denied
            do {
                let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
                let permissions = StubPermissions()
                permissions.requestResults[.microphone] = .denied
                let controller = makeController(settings, initialPage: .microphone, permissions: permissions)
                controller.voiceStateForTesting.select(.appleSpeech)
                await controller.voiceStateForTesting.acceptAppleHyperglideConsentAndRequestMacOS()?.value
                defer { controller.windowForTesting.close() }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step6-mic-denied-\(code)")
            }

            // 5. Step 6: Speech recognition denied (mic granted)
            do {
                let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
                let permissions = StubPermissions()
                permissions.requestResults[.microphone] = .granted
                permissions.requestResults[.speechRecognition] = .denied
                let controller = makeController(settings, initialPage: .microphone, permissions: permissions)
                controller.voiceStateForTesting.select(.appleSpeech)
                await controller.voiceStateForTesting.acceptAppleHyperglideConsentAndRequestMacOS()?.value
                defer { controller.windowForTesting.close() }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step6-speech-denied-\(code)")
            }

            // 6. Step 6: Unsupported language for on-Mac model (ja-JP)
            do {
                let settings = makeSettings(language: language, voiceLocale: "ja-JP")
                let controller = makeController(settings, initialPage: .microphone)
                defer { controller.windowForTesting.close() }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step6-unsupported-lang-\(code)")
            }

            // 7. Step 6: Granted (local model ready)
            do {
                let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
                settings.voiceAccuracy = .parakeetV3
                settings.localPushToTalk = true
                let permissions = StubPermissions()
                permissions.states[.microphone] = .granted
                let store = makeModelStore(installed: true, ready: true)
                let controller = makeController(settings, initialPage: .microphone, permissions: permissions, voiceModel: store)
                defer { controller.windowForTesting.close() }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step6-ready-\(code)")
            }

            // 8. Step 7: Typing only (no mic)
            do {
                let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
                let controller = makeController(settings, initialPage: .trial)
                defer { controller.windowForTesting.close() }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step7-typing-\(code)")
            }

            // 9. Step 7: Downloading progress
            do {
                let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
                settings.voiceAccuracy = .parakeetV3
                settings.localPushToTalk = true
                let permissions = StubPermissions()
                permissions.states[.microphone] = .granted
                let gate = AsyncStream<Void>.makeStream()
                let store = makeModelStore(installed: false, ready: false, downloader: { @Sendable _, _, progress in
                    progress(0.62)
                    for await _ in gate.stream { break }
                })
                store.prepare(allowDownload: true)
                let controller = makeController(settings, initialPage: .trial, permissions: permissions, voiceModel: store)
                defer {
                    gate.continuation.finish()
                    store.cancelPreparation()
                    controller.windowForTesting.close()
                }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step7-downloading-\(code)")
            }

            // 10. Step 7: Voice ready + success ("Pokaż komendy" / "Show commands")
            do {
                let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
                settings.voiceAccuracy = .parakeetV3
                settings.localPushToTalk = true
                let permissions = StubPermissions()
                permissions.states[.microphone] = .granted
                let store = makeModelStore(installed: true, ready: true)
                let controller = makeController(settings, initialPage: .trial, permissions: permissions, voiceModel: store)
                controller.trialStateForTesting.submit(language == .polish ? "Pokaż komendy" : "Show commands")
                defer { controller.windowForTesting.close() }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step7-success-commands-\(code)")
            }

            // 11. Step 7: Other recognized command ("To zadziała po zamknięciu tego okna.")
            do {
                let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
                settings.voiceAccuracy = .parakeetV3
                settings.localPushToTalk = true
                let permissions = StubPermissions()
                permissions.states[.microphone] = .granted
                let store = makeModelStore(installed: true, ready: true)
                let controller = makeController(settings, initialPage: .trial, permissions: permissions, voiceModel: store)
                controller.trialStateForTesting.submit(language == .polish ? "Otwórz T3 Code" : "Open T3 Code")
                defer { controller.windowForTesting.close() }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step7-other-command-\(code)")
            }

            // 12. Step 7: Unrecognized command
            do {
                let settings = makeSettings(language: language, voiceLocale: language == .polish ? "pl-PL" : "en-US")
                settings.voiceAccuracy = .parakeetV3
                settings.localPushToTalk = true
                let permissions = StubPermissions()
                permissions.states[.microphone] = .granted
                let store = makeModelStore(installed: true, ready: true)
                let controller = makeController(settings, initialPage: .trial, permissions: permissions, voiceModel: store)
                controller.trialStateForTesting.submit(language == .polish ? "Pokaż kamienie" : "Show comets")
                defer { controller.windowForTesting.close() }
                try await settle(controller.windowForTesting, milliseconds: 400)
                save(controller.windowForTesting, "step7-unrecognized-\(code)")
            }
        }
    }
}
