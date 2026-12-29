import AppKit
import AVFoundation
import Combine
import GlideCore
import os

/// Wires the components together. Owns every long-lived object.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: "app.hyperglide", category: "app")
    private let settings = AppSettings.shared
    private let launchPersistence: SettingsPersistenceLaunch?
    private let saveStatus = SettingsSaveStatus()
    private var saveMonitor: SettingsSaveMonitor?
    private lazy var quitCoordinator = QuitConfirmationCoordinator(
        shouldAsk: { [weak self] in self?.saveStatus.blocksUserQuit ?? false },
        settleCopies: { [weak self] in QuitConfirmationCoordinator.settleCopies(of: self?.skills.review) }
    )

    /// Production keeps this nil until real window readers and confirmed forms exist.
    private let injectedSkillReviewSetup: SkillReviewSetup?

    init(launchPersistence: SettingsPersistenceLaunch? = nil, skillReviewSetup: SkillReviewSetup? = nil) {
        self.launchPersistence = launchPersistence ?? SettingsPersistenceLaunch.takePendingLive()
        self.injectedSkillReviewSetup = skillReviewSetup
        super.init()
    }

    private var permissions: PermissionsManager!
    private var permissionCard: PermissionCardController!
    private let screenRelaunchState = ScreenPermissionRelaunchState()
    private var missingPermissionCoordinator: MissingPermissionCoordinator!
    private var perception: PerceptionEngine!
    private var overlay: OverlayController!
    private var executor: ActionExecutor!
    private var panel: CommandPanelController!
    private var speaker: ReplySpeaker!
    private var uiFanout: AgentUIFanout!
    private var session: ModelSessionRouter!
    private let apiKeys = APIKeyStore.shared
    private var agent: AgentController!
    private var speech: SpeechListener!
    /// Single-owner microphone arbiter and standby lifecycle controller (separate from `isVoiceCaptureActive`).
    private var microphoneCoordinator: MicrophoneCoordinator!
    /// Extracted wiring connecting `MicrophoneCoordinator` to PTT handoff, ReplySpeaker, AwayObserver, Astra clips, and settings.
    private var voiceStandbyBridge: VoiceStandbyBridge!
    /// C1 wake-phrase standby consent card, command routing, and UI state sync.
    private var standbyCoordinator: StandbyCoordinator!
    private let standbyUIState = StandbyUIState()
    private var trialLeaseCancellable: AnyCancellable?
    private var activity: UserActivityMonitor!
    private var shortcuts: ShortcutCenter!
    /// Held-shortcut clips for GPT-6.3 Astra (screen frames + system sound, sent on release).
    private var astraClip: AstraClipController?
    /// The capture of the clip being recorded; a new one per clip.
    private var astraCapture: AstraCapture?
    /// The panel was hidden when the clip started: hide it again if the clip is cancelled.
    private var astraClipOpenedPanel = false
    /// When the clip being recorded started recording (the clip row counts the seconds).
    private var astraClipRecordingStartedAt: Date?
    private var statusItem: StatusItemController!
    private var orb: OrbController!
    private var loginItem: LoginItemController!
    private var localCommands: LocalCommandRouter!
    /// Where the user works. The reading starts in the hold timer's task (the shortcut), at the first recognized words (a
    /// conversation) or just before the bar takes the keyboard; the app's answers come later.
    private var commandTargets: CommandTargetTracker!
    /// Stop, cancellation and Apple Speech consent (R6) where the settings, the bar, the local router and the microphone meet.
    private var speechAndStopCoordinator: SpeechAndStopCoordinator!
    /// Single shortcut/voice entry gate for Step 7 (Trial); outside this gate, bar push-to-talk is untouched.
    private lazy var trialGate = TrialShortcutGate(
        onBarPress: { [weak self] in self?.hotKeyPressed() },
        onBarRelease: { [weak self] in self?.hotKeyReleased() },
        onCancelBarCaptureAndResetPTT: { [weak self] in
            guard let self else { return }
            self.speaker?.stop()
            self.dropVoice()
            self.handlePTTEffects(self.ptt.resetAll())
        }
    )
    /// Single source of truth for whether any Hyperglide microphone (bar or setup trial) is live.
    private let microphoneIndicator = ActiveMicrophoneIndicator()
    private lazy var notes = NoteShelf(settings: settings, screenCapture: perception.capture, permissions: permissions)
    private lazy var skills: SkillLibrary = {
        let keychain: any SkillIntegrityKeychain = apiKeys.usesKeychain
            ? KeychainSkillIntegrityStore()
            : DisabledSkillIntegrityKeychain()
        let reviewSetup = injectedSkillReviewSetup.map { SkillCommandLauncher.wiringBarStartCard(into: $0, panel: panel) }
        let library = SkillLibrary(store: SkillLibraryStore(keychain: keychain), studioMode: studio, reviewSetup: reviewSetup)
        library.review?.onActing = { [weak self] in
            self?.isSkillActing = $0
            if $0 { self?.supersedeAstraClip() }
            self?.watchForTakeover()
        }
        library.review?.onNewTask = { [weak self] in self?.startTaskAfterSkill($0, source: $1) }
        return library
    }()
    private lazy var agents: MCPAgents? = {
        guard apiKeys.usesKeychain else { return nil }
        return .live(folder: launchPersistence?.folder, settings: settings, shelf: notes.archive, skills: skills.store, starter: agentStarts)
    }()
    private lazy var agentStarts = SkillAgentStarts(gate: SkillAgentStartGate(
        panel: panel,
        library: skills,
        isBusyElsewhere: { [weak self] in
            guard let self else { return true }
            // A card with a code is a question too.
            return self.isBusyBesidesSkills || self.agents?.connections.card != nil
        },
        isVoiceCaptureActive: { [weak self] in self?.isVoiceCaptureActive ?? true },
        isShortcutSessionActive: { [weak self] in self?.ptt.isSessionActive ?? true },
        isRecognizingWords: { [weak self] in self?.speech?.isWaitingForModel ?? false },
        isStandbyListeningForCommand: { [weak self] in self?.microphoneCoordinator?.isStandbyListeningForCommand ?? false }
    ), shelf: notes.archive)
    private var isBusyBesidesSkills: Bool {
        agent.phase.isBusy || localCommands.isBusy || panel.hasPendingConfirmation || isAstraClipCapturing
    }
    /// A skill acts in another window right now, which it doesn't while it waits for the user.
    private var isSkillActing = false
    private lazy var skillGate = SkillCommandGate(skill: { [weak self] in self?.skills.review?.model },
                                                  expand: { [settings] in settings.commandRequest(for: $0) },
                                                  sheets: { [weak self] in self?.skills.review?.sheets })
    private lazy var skillLauncher = SkillCommandLauncher(
        library: skills,
        panel: panel,
        gate: skillGate,
        speechLocale: { [settings] in settings.speechLocale.identifier },
        isBusyElsewhere: { [weak self] in self?.isBusyBesidesSkills ?? false },
        stopAll: { [weak self] in self?.stopTask() }
    )
    private let studio = GlideStudioMode.shared
    private let cue = ZergCue()
    /// Made on first use or once the launch is over: listing the audio devices alone takes about 100 ms.
    private lazy var settingsWindow = SettingsWindowController(
        settings: settings,
        // A choice about to be made: the path as given, confirmed by `claude auth status` only.
        claudeCheck: { path in await ClaudeCLI.status(override: path, exactPath: true) },
        permissions: permissions,
        shortcuts: shortcuts,
        loginItem: loginItem,
        updates: updates?.model,
        saveStatus: saveStatus,
        screenRelaunchState: screenRelaunchState,
        standby: standbyUIState,
        onOpenPermissionCard: { [weak self] kind in self?.missingPermissionCoordinator?.openSettingsWithCard(kind) },
        onRelaunchForScreenPermission: { [weak self] in
            self?.missingPermissionCoordinator?.relaunchAppPreservingBarDraft()
        },
        onOpenSkills: { [weak self] in self?.skills.show() },
        agents: agents,
        onLicenses: { [weak self] in self?.showLicenses() })
    /// nil in a copy that wasn't started from an app bundle, and in the debug modes: those never ask GitHub.
    private var updates: UpdateCoordinator?
    /// Only reads, on a connection of its own, so it never gets in the way of the user's recording commands.
    private let recordingProbe = ScreenStudioControl()
    private var isRecordingElsewhere = false
    private var onboarding: OnboardingWindowController?
    private var licensesWindow: LicensesWindowController?

    private var cancellables = Set<AnyCancellable>()
    private var awayObserver: AwayObserver?

    private var ptt = PushToTalkStateMachine()
    private var pttHoldTimer: Task<Void, Never>?
    private var pttOpenedPanel = false
    private var pttSessionStartTask: Task<Void, Never>?
    /// Every voice start and explicit stop claims it, so a start that finishes late never stops a newer session.
    private let voiceGate = VoiceStartGate()
    private var manualVoiceStarting = false
    private var activeTranscribingHideIfEmpty = false
    /// Words said on the plan-limit card: only the card hears them, however late they come.
    private var handoverVoice: HandoverVoiceRoute!

    /// Coordinates `claude` binary discovery (cheap `stat` first, single background lookup fallback)
    /// and ensures prewarm starts as soon as the binary is found.
    private var claudeStartup: ClaudeStartupCoordinator!

    /// The API model the HTTP backend's conversation started with (and its provider), so a model picked
    /// in the middle of a task applies to the next task instead of the rest of this one.
    private let launchedAPI = APIConnectionPin()
    /// `agent.mayStartAI`, with the last status check's answer for the active connection.
    private let startGate = ModelStartGate()
    /// Reads the account of a Codex model activated earlier, by itself after launch.
    private var codexStartupCheck: CodexStartupCheck?
    /// The connection of the interpretation's own requests; it shares nothing with the agent's session.
    private lazy var interpretationSession = HTTPModelSession.makeURLSession()
    /// Disposable Claude CLI interpretation runner (separate from `session` and `AgentController`).
    private var claudeShelfInterpreter: ClaudeShelfInterpreter?
    /// The connection the shown conversation was last seen with, to notice a change of account or key between tasks.
    private var lastSeenConnection: ConnectionIdentity?
    /// Last seen base URLs, key revisions, and Claude account mark so in-session changes invalidate handover state.
    private var lastKnownBaseURLs: [String: String] = [:]
    private var lastKnownKeyRevisions: [String: UInt64] = [:]
    private var lastKnownClaudePath: String = ""
    private var lastKnownClaudeAccountMark: HandoverAccountMark?
    /// Whether the panel shows a setup hint, and when it was last re-checked because the panel opened
    /// or a task ended.
    private var showsSetupHint = false
    private var lastHintRefresh: ContinuousClock.Instant?
    /// Goes up with every `setSetupHint`, so a slow `checkLocalServer` never overwrites a newer hint.
    private var setupHintRevision: UInt64 = 0

    // MARK: Launch

    /// The user's own app notes: ~/Library/Application Support/Hyperglide/AppNotes.json, `{"bundle.id": "note"}`.
    private static func loadAppNotes() {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let url = support.appendingPathComponent("Hyperglide/AppNotes.json")
        guard let data = try? Data(contentsOf: url) else { return }
        AppNotes.custom = AppNotes.parse(data)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = CommandLine.arguments
        if let launchPersistence {
            let domain = launchPersistence.domain
            let monitor = launchPersistence.makeMonitor(
                status: saveStatus,
                isAnotherCopyRunning: { NSRunningApplication.runningApplications(withBundleIdentifier: domain).count > 1 }
            )
            saveMonitor = monitor
            settings.privacyMarkerHandler = monitor
        }
        UIQuitAction.handler = { [weak self] in self?.requestUserQuit() }
        AppearanceStore.shared.follow(settings)
        ScreenshotSwitches.shared.follow(settings)
        Self.loadAppNotes()
        // Before anything can edit an address.
        apiKeys.recordStartupAddresses(settings.legacyKeyAddresses)
        // Only the bundled app: `swift run` has preferences of its own,
        // which say nothing about where the app's keys were used.
        if Bundle.main.bundleIdentifier != nil { apiKeys.recordLegacyAddresses(settings.legacyKeyAddresses) }

        #if !DEBUG
        // The debug modes act with the app's own Accessibility and Screen Recording permissions and use the
        // saved keys, so a release build never runs them: any process could otherwise launch the app with
        // flags to read the screen, operate the Mac or send a key elsewhere. Build with `swift run` to use them.
        if let message = DebugOptions.releaseRejection(for: arguments) {
            FileHandle.standardError.write(Data(message.utf8))
            exit(2)
        }
        #endif

        if arguments.contains("--bench") {
            Task { [settings] in
                let code = await LatencyBench.run(arguments: arguments, settings: settings)
                exit(code)
            }
            return
        }
        if arguments.contains("--transcribe-bench") {
            Task { exit(await TranscribeBench.run(arguments: arguments)) }
            return
        }
        if arguments.contains("--list-models") {
            Task { [settings] in exit(await ModelListing.run(arguments: arguments, settings: settings)) }
            return
        }
        // The snapshot must never touch the Keychain (it could show a password prompt nobody answers).
        if arguments.contains("--panel-snapshot") { apiKeys.usesKeychain = false }

        permissions = PermissionsManager()
        permissionCard = PermissionCardController(permissions: permissions)
        perception = PerceptionEngine(settings: settings, permissions: permissions)
        overlay = OverlayController()
        executor = ActionExecutor(resolver: perception, overlay: overlay, settings: settings,
                                  consentEnvironment: .live(permissions: permissions))

        // Debug modes that run the agent without the panel (so they never read other providers' keys).
        if arguments.contains("--dry-run") {
            let task = DebugOptions.value(after: "--dry-run", in: arguments) ?? "What's on my screen?"
            let options = DebugOptions(arguments: arguments)
            perception.start()
            Task { [settings, perception] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let perception else { exit(1) }
                exit(await DryRun.run(task: task, options: options, settings: settings, perception: perception))
            }
            return
        }
        if arguments.contains("--run-task") {
            perception.start()
            Task { [settings, perception, executor, permissions] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let perception, let executor, let permissions else { exit(1) }
                exit(await TaskRunner.run(arguments: arguments, settings: settings, perception: perception,
                                          executor: executor, permissions: permissions))
            }
            return
        }

        panel = CommandPanelController(settings: settings, studioMode: studio)
        speaker = ReplySpeaker(settings: settings)
        microphoneCoordinator = MicrophoneCoordinator(
            voiceModel: VoiceModelStore.shared,
            localeIdentifier: settings.speechLocale.identifier,
            deviceUID: settings.voiceInputDeviceUID,
            standbyLevelHandler: { [weak panel] level in
                Task { @MainActor in panel?.setVoiceLevel(level) }
            }
        )
        voiceStandbyBridge = VoiceStandbyBridge(microphoneCoordinator: microphoneCoordinator)
        standbyCoordinator = StandbyCoordinator(
            settings: settings,
            voiceModel: VoiceModelStore.shared,
            microphoneCoordinator: microphoneCoordinator,
            panel: panel,
            uiState: standbyUIState,
            playWakeCue: { [weak self] in
                guard let self, self.studio.shouldPlayCues else { return }
                self.cue.play(.start)
            },
            showNotice: { [weak self] text in
                guard let self else { return }
                if self.panel.isVisible && !self.panel.hasPendingConfirmation {
                    self.panel.showLocalFeedback(text, error: false)
                } else {
                    self.orb?.showTransientNotice(text)
                }
            },
            stopTask: { [weak self] in self?.stopTask() },
            submitCommand: { [weak self] text in
                guard let self else { return }
                self.submitToAgent(text, source: .voice, target: self.commandTargets.target(), begun: self.standbyCoordinator.deliveredSkill)
            }
        )
        standbyCoordinator.skillForUtterance = { [weak self] in self?.skillGate.utterance ?? SkillUtterance(run: nil, begun: 0) }
        voiceStandbyBridge.wireReplySpeaker(speaker)
        MicrophoneCheck.shared.onClaimMicrophone = voiceStandbyBridge.makeMicrophoneCheckClaimer { [weak self] in
            self?.settings.voiceInputDeviceUID ?? ""
        }
        let speechEnv = voiceStandbyBridge.makeSpeechEnvironment()
        speech = SpeechListener(settings: settings, voiceModel: VoiceModelStore.shared, environment: speechEnv)
        speech.skillForUtterance = { [weak self] in self?.skillGate.utterance ?? SkillUtterance(run: nil, begun: 0) }
        commandTargets = CommandTargetTracker(barHasKeyboard: { [weak self] in self?.panelIsKey ?? false })
        panel.onWillTakeKeyboard = { [weak self] in self?.commandTargets.barWillTakeKeyboard() }
        panel.onLostKeyboard = { [weak self] in self?.commandTargets.barLostKeyboard() }
        speech.targetForUtterance = { [weak self] mode in
            guard let self else { return nil }
            guard mode == .pushToTalk else { return self.commandTargets.target() }
            guard case .starting(let session) = self.ptt.state else { return nil }
            return self.commandTargets.takeHold(session: session)
        }
        uiFanout = AgentUIFanout(panel: panel, speaker: speaker) { [weak self] in
            // Don't speak into active dictation/trial/clip, or while standby is actively listening for a command.
            // Plain standby watching ("Czuwam") — including background prefix checks — never suppresses replies.
            guard let self else { return false }
            return self.voiceStandbyBridge.shouldSuppressReplySpeech(
                isVoiceCaptureActive: self.isVoiceCaptureActive,
                isAstraClipCapturing: self.isAstraClipCapturing,
                isStudioActive: self.studio.isActive
            )
        }

        let settings = self.settings
        // Runs on the main actor at launch and on every hotkey press, so it must never block.
        session = ModelSessionRouter(
            wantsAPI: { settings.effectiveAgentAPIPreset != nil },
            makeClaude: { [weak self] in ClaudeSession(configProvider: { [weak self] in self?.claudeLaunchConfig() }) },
            makeHTTP: { [weak self] in
                let http = HTTPModelSession(configProvider: { [weak self] in try self?.httpSessionConfig() })
                http.onDataRetentionRefusal = { [weak self] config in
                    self?.settings.handleAnthropicDataRetentionRefusal(for: config)
                }
                return http
            },
            wantsOpenCode: { settings.effectiveAgentAPIPreset?.backend == .openCode },
            makeOpenCode: { [weak self] in OpenCodeSession(configProvider: { [weak self] in try? self?.httpSessionConfig() }) })
        agent = AgentController(session: session, perception: perception, executor: executor, ui: uiFanout,
                                settings: { [apiKeys] in settings.agentSettings(keys: apiKeys) })
        // Straight to the agent: `orb?.willSubmit()` and the recent model pairs belong to real tasks only.
        handoverVoice = HandoverVoiceRoute(panel: panel, speech: speech) { [weak self] words, source in
            self?.agent.submit(words, source: source)
        }
        // The key and address of the connection a task, a pause or a clip uses stay as they are until it ends; no
        // model is activated meanwhile (a clip counts until its analysis is back, also after a cancel).
        // Only `self`, weakly: the settings and the key store keep these closures.
        let isInUse: @MainActor (String) -> Bool = { [weak self] id in
            guard let self, let agent = self.agent else { return false }
            let active = self.settings.isAIActivated ? self.settings.effectiveAgentProviderID : nil
            return ModelStartGate.isInUse(id, agentBusy: agent.phase.isBusy, taskProvider: agent.connectionInUse?.provider,
                                          activeProvider: active,
                                          clipHoldsConnection: self.astraClip?.isConnectionInUse ?? false,
                                          handoverProviders: agent.handoverConnectionsInUse)
        }
        apiKeys.isInUse = isInUse
        settings.isConnectionInUse = isInUse
        settings.isActivationBusy = { [weak self] in
            guard let self, let agent = self.agent else { return false }
            return agent.phase.isBusy || (self.astraClip?.isConnectionInUse ?? false)
        }
        settings.onModelActivated = { [weak self] in self?.modelActivated() }
        agent.mayStartAI = { [weak self] current in
            guard let self else { return false }
            return self.startGate.refusal(current, settings: self.settings, keys: self.apiKeys) == nil
        }
        // Instant shortcuts go to the app in front. When that is Glide itself (after Settings), the
        // keys would land here: nil sends the request to the model, which hands activation back first.
        agent.frontmostBundleID = {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
            return app.bundleIdentifier
        }
        // nil above also means "unknown", which still lets global shortcuts run: tell Glide apart.
        agent.frontmostIsSelf = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        }

        agent.effectiveEffort = { settings.effectiveAgentEffort }
        perception.capture.rules?.connect(to: agent)

        // Wire plan-limit handover policy and callbacks.
        agent.handoverPolicy = { [weak self] limited in
            guard let self else { return .none }
            return self.settings.handoverPolicy(for: limited)
        }
        settings.onHandoverSettingsChanged = { [weak self] in
            self?.agent.reconcileSubstitutionAfterSettingsChange()
        }
        panel.onSubstitutionExpired = { [weak self] in self?.agent.reconcileSubstitutionAfterSettingsChange() }
        agent.handoverConfiguredModelID = { [weak self] in self?.settings.model }
        agent.onHandoverModelOverrideChanged = { [weak self] override in
            guard let self else { return }
            self.settings.setActiveAgentModelOverride(override)
            self.claudeShelfInterpreter?.syncConfiguration()
            if override != nil {
                self.localCommands?.supersedeInterpretation()
            }
        }
        agent.handoverSuccessorIdentity = { [weak self] successor in
            guard let self else { return nil }
            return self.settings.handoverIdentity(for: successor, keys: self.apiKeys)
        }
        agent.handoverCheckReadiness = { [weak self] successor in
            guard let self else { return L10n.tr("codex.status.not_checked") }
            return try await self.settings.modelReadinessProblem(forModel: successor.modelID, keys: self.apiKeys)
        }
        agent.handoverIsConnectionBusyElsewhere = { [weak self] providerID in
            guard let self else { return false }
            return providerID == ModelPreset.codex.id && (self.astraClip?.isConnectionInUse ?? false)
        }
        agent.handoverSuccessorAllowsScreenshots = { [weak self] successor in
            guard let self else { return false }
            return self.settings.effectiveScreenshotPolicy(for: successor.modelID) != .never
        }
        agent.handoverPrimaryAccountMark = { provider in
            switch provider {
            case .claude:
                return HandoverAccountMark.currentClaude()
            case .codex:
                return HandoverAccountMark.codex(snapshot: CodexAccountTracker.shared.snapshot)
            }
        }
        agent.handoverIsModelSelectionInProgress = { [weak self] in
            self?.settings.checkingModelID != nil
        }
        lastKnownBaseURLs = settings.providerBaseURLs
        lastKnownClaudePath = settings.claudePath
        lastKnownClaudeAccountMark = HandoverAccountMark.currentClaude()
        lastKnownKeyRevisions = Dictionary(uniqueKeysWithValues: ModelPreset.all.map { ($0.id, apiKeys.credentialRevision(for: $0.id)) })
        agent.noteAutomaticSuccessorIdentities()

        perception.start()
        CaptureMenuVisibility.shared.start()

        if arguments.contains("--dump-screen") {
            dumpScreenAndExit()
            return
        }
        if let base = DebugOptions.value(after: "--panel-snapshot", in: arguments) {
            Task { await self.runSnapshots(base: base) }
            return
        }
        claudeStartup = ClaudeStartupCoordinator(prewarm: { [weak self] in self?.agent.prewarm() })
        settings.persistMigratedAIActivationIfNeeded()
        // Check cached/well-known paths via `stat` first; only fall back to a background login shell if needed.
        claudeStartup.prepare(usesClaudeCode: settings.usesClaudeCode, override: settings.claudePath)

        panel.delegate = self
        panel.setModel(settings.barModelID)
        let pendingDraftStore = PendingBarDraftStore.defaultStore()
        _ = Self.restorePendingBarDraft(from: pendingDraftStore, into: panel)
        missingPermissionCoordinator = MissingPermissionCoordinator(
            permissions: permissions,
            reminders: PermissionReminderPolicy(settings: settings),
            panel: panel,
            card: permissionCard,
            screenRelaunchState: screenRelaunchState,
            draftStore: pendingDraftStore,
            mayRelaunch: { [weak self] in QuitConfirmationCoordinator.mayEndHandover(of: self?.skills.review) },
            onBeforeRelaunch: { [weak self] in self?.prepareForRelaunch() }
        )
        panel.onMissingPermission = { [weak self] requirement, instruction in
            self?.missingPermissionCoordinator.handle(requirement, instruction: instruction)
        }
        panel.onPermissionPrimaryAction = { [weak self] notice in
            self?.missingPermissionCoordinator.performPrimaryAction(for: notice)
        }
        panel.onPermissionSecondaryAction = { [weak self] notice in
            self?.missingPermissionCoordinator.performSecondaryAction(for: notice)
        }
        panel.onPermissionNotNow = { [weak self] requirement in
            self?.missingPermissionCoordinator.notNow(for: requirement)
        }

        agent.onPhaseChange = { [weak self] phase in self?.agentPhaseChanged(phase) }
        uiFanout.onTaskStarted = { [weak self] in self?.taskStarted() }
        uiFanout.onNeedsAISetup = { [weak self] instruction in self?.handleAISetupRequired(for: instruction) }
        uiFanout.onMissingPermission = { [weak self] requirement, instruction in
            self?.missingPermissionCoordinator.handle(requirement, instruction: instruction)
        }
        uiFanout.guardRetry { [weak self] in
            guard let self else { return false }
            // A repeated task looks at the screen like any other. Once the sheet is gone the same button is asked again.
            if self.skillLauncher.waitsForSheet(goOn: { [weak self] in self?.panel.model.onRetry() }) { return false }
            return self.agent.mayRepeatWhatIsShown()
        }
        lastSeenConnection = settings.agentSettings(keys: apiKeys).connection
        uiFanout.onConnectionChanged = { [weak self] in
            self?.overlay.clearAnnotations()
            self?.overlay.hideAgentCursor()
        }

        wireLocalCommands()
        wireSpeechAndStop()
        wireSpeech()
        skillLauncher.attachToPanel()
        setUpAstraClip()
        prepareVoiceModelIfVoiceIsUsed()
        wireActivityMonitor()
        setUpShortcuts()
        observeSettings()

        awayObserver = voiceStandbyBridge.makeAwayObserver(
            onResetVoice: { [weak self] in
                self?.resetVoiceWhenAway()
                self?.permissionCard?.close()
            }
        )

        loginItem = LoginItemController(service: SystemLoginItemService())

        let openLicenses: () -> Void = { [weak self] in self?.showLicenses() }

        statusItem = StatusItemController(
            settings: settings,
            hotKeyName: settings.hotKey.displayName,
            onShowNotes: panel.model.onOpenNotes,
            onShowPanel: { [weak self] in self?.showPanel() },
            onStopTask: { [weak self] in self?.stopFromStatusMenu() },
            onNewConversation: { [weak self] in self?.newConversation() },
            onSettings: { [weak self] in self?.settingsWindow.show() },
            onSetup: { [weak self] in self?.showOnboardingFromMenu() },
            onLicenses: openLicenses,
            onQuit: { [weak self] in self?.requestUserQuit() },
            studioMode: .shared,
            loginItem: loginItem,
            onLoginItemNeedsAttention: { [weak self] in self?.openLoginItemSettings() },
            onShowUpdate: { [weak self] in self?.updates?.showWindow() },
            onShowPairing: { [weak self] in self?.agents?.card.takeKeyboard() },
            onTurnOffAccess: { [weak self] in self?.agents?.connections.remote?.turnOff() },
            saveStatus: saveStatus,
            standby: standbyUIState
        )
        // Stop Task also ends a local command (or its question), an Apple Speech/Standby card, a Step 7 trial microphone,
        // or an active standby command wait after the wake phrase (never plain standby watching).
        statusItem.hasOtherStoppableWork = { [weak self] in
            guard let self else { return false }
            return (self.speechAndStopCoordinator?.hasOtherStoppableWork ?? false)
                || self.panel.hasPendingStandbyConsent
                || self.skillLauncher.hasStoppableWork
                || self.panel.model.clipStatus != nil
                || (self.onboarding?.isTrialVoiceActive ?? false)
                || (self.microphoneCoordinator?.isStandbyListeningForCommand ?? false)
        }

        Task { [weak self] in
            // Ready before it is asked for, but not in the way of the launch.
            try? await Task.sleep(for: .seconds(6))
            _ = self?.settingsWindow
        }

        microphoneIndicator.observeBar(panel.model.$isListening.eraseToAnyPublisher())
        microphoneIndicator.observeStandby(microphoneCoordinator.$isStandbyMicrophoneOpen.eraseToAnyPublisher())
        microphoneIndicator.observeMicrophoneCheck(
            MicrophoneCheck.shared.$phase
                .map { $0 == .starting || $0 == .recording }
                .eraseToAnyPublisher()
        )
        microphoneIndicator.$isListening
            .removeDuplicates()
            .sink { [weak self] listening in self?.statusItem.setListening(listening) }
            .store(in: &cancellables)
        orb = OrbController(bar: panel, settings: settings, defaults: TrackedSettingsDefaults.live,
                            standby: standbyUIState,
                            toggleBar: { [weak self] in self?.togglePanel() },
                            openAppearance: { [weak self] in
                                self?.settingsWindow.selectSection(.appearance)
                                self?.settingsWindow.show()
                            },
                            openSkills: { [weak self] in
                                self?.skills.show()
                            })

        startUpdates()
        startAgents()

        // The orb works in every onboarding and permission state (Preview 9, section A).
        orb.start()
        // Whatever opens below, also nothing when the app starts with the Mac: the first command finds the account read.
        codexStartupCheck = CodexStartupCheck(settings: settings, keys: apiKeys, gate: startGate,
                                              onProblem: { [weak self] in self?.showCodexAccountHint($0) })
        codexStartupCheck?.checkIfNeeded()
        _ = Self.performInitialLaunch(
            settings: settings,
            currentVersion: Brand.launchVersionStamp(),
            appleEvent: NSAppleEventManager.shared().currentAppleEvent,
            openWizard: { self.showOnboarding(startingAt: $0) },
            showBarWithoutFocus: { self.showPanelWithoutFocus() }
        )

        // Spawn the Claude Code process now so the first instruction doesn't pay its startup cost
        // (or as soon as the background lookup finds the binary). Status checks run afterward so
        // they never block prewarm.
        prewarmAgentIfReady()

        Task { await refreshClaudeStatus() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // External requests (logout, shutdown, another app, relaunch after consent, updater) never prompt.
        // User quit from the Hyperglide menu and ⌘Q go through `quitCoordinator`.
        QuitConfirmationCoordinator.externalTerminationReply
    }

    func applicationWillTerminate(_ notification: Notification) {
        TrackedSettingsDefaults.live.setWriteHandler(nil)
        saveMonitor?.stop()
        UIQuitAction.handler = nil
        codexStartupCheck?.stop()
        awayObserver?.stop()
        awayObserver = nil
        localCommands?.cancel()
        if let permissions, let panel {
            Self.savePendingBarDraftOnTerminateIfNeeded(
                screenRelaunchState: screenRelaunchState,
                permissions: permissions,
                draftText: panel.model.input,
                store: PendingBarDraftStore.defaultStore()
            )
        }
        permissionCard?.close()
        agents?.stop()
        FieldPaste.restorePendingClipboards()
        cue.stop()
        trialGate.resetAll()
        handlePTTEffects(ptt.resetAll())
        cancelAstraClip(reset: true)
        voiceGate.claim()
        manualVoiceStarting = false
        speech?.cancelPendingDeliveries()
        speech?.stop()
        standbyCoordinator?.shutdown()
        voiceStandbyBridge?.shutdown()
        speaker?.stop()
        activity?.stop()
        perception?.stop()
        session?.shutdown()
        claudeShelfInterpreter?.shutdown()
        shortcuts?.releaseAll()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.performReopen(
            settings: settings,
            openWizard: { self.showOnboardingFromMenu() },
            showBar: { self.showPanel() }
        )
        return true
    }

    /// Executes the Preview 9 first-launch policy from the Apple Event through `OnboardingLaunchPolicy` to UI actions.
    @discardableResult
    static func performInitialLaunch(
        settings: AppSettings,
        currentVersion: String,
        appleEvent: NSAppleEventDescriptor?,
        openWizard: (OnboardingPage) -> Void,
        showBarWithoutFocus: () -> Void
    ) -> OnboardingLaunchPolicy.Resolution {
        let launch = OnboardingLaunchPolicy.resolve(
            isOnboardingFinished: settings.isOnboardingFinished,
            savedStep: settings.onboardingStep,
            isLegacyIncomplete: settings.onboardingUpdatedIncomplete,
            lastLaunchedVersion: settings.lastLaunchedAppVersion,
            currentVersion: currentVersion,
            hasExistingProfile: settings.hasExistingProfileAtInit,
            launchedAsLoginItem: AppLaunchContext.isLaunchedAsLoginItem(event: appleEvent)
        )
        settings.recordLaunchedVersion(
            currentVersion,
            markUpdatedIncomplete: launch.profile == .updatedIncomplete
        )
        switch launch.action {
        case .openNothing:
            break
        case .openWizard(let step):
            openWizard(step)
        case .showBarWithoutFocus:
            showBarWithoutFocus()
        }
        return launch
    }

    /// Reopening the running app (e.g. clicking it in Finder) resumes unfinished onboarding on its saved step,
    /// and opens the bar once onboarding is finished or skipped.
    static func performReopen(
        settings: AppSettings,
        openWizard: () -> Void,
        showBar: () -> Void
    ) {
        if !settings.isOnboardingFinished {
            openWizard()
        } else {
            showBar()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        loginItem?.refresh()
        microphoneCoordinator?.refreshMicrophonePermission()
    }

    private func openLoginItemSettings() {
        settingsWindow.selectSection(.behavior)
        settingsWindow.show()
    }

    // MARK: Updates

    /// The only updater of the app. Only a normal launch gets here.
    private func startUpdates() {
        guard let updater = SystemUpdateEnvironment.makeUpdater(),
              let installed = UpdateVersion(infoPlist: Bundle.main.infoDictionary ?? [:]) else { return }
        let model = UpdateModel(installed: installed)
        let window = UpdateWindowController(model: model)
        window.taken = { [weak self] in self?.taken(in: $0) ?? [] }
        let quiet = UpdateQuiet(
            settings: settings, panel: panel, studio: studio, voiceModel: .shared,
            agentIsBusy: { [weak self] in self?.agent.phase.isBusy ?? false },
            commandIsBusy: { [weak self] in self?.localCommands.isBusy ?? false },
            voiceIsActive: { [weak self] in
                guard let self else { return false }
                // Standby watching ("Czuwam") allows updates; an in-progress command after the wake phrase blocks them.
                return self.isVoiceCaptureActive || self.ptt.isSessionActive || self.speaker.isSpeaking
                    || MicrophoneCheck.shared.phase != .idle
                    || (self.microphoneCoordinator?.isStandbyCommandInProgress ?? false)
            },
            otherRecording: { [weak self] in self?.isRecordingElsewhere ?? false },
            clip: { [weak self] in self?.astraClip },
            onboarding: { [weak self] in self?.onboarding },
            settingsWindow: { [weak self] in self?.settingsWindow },
            settingsSaveFailed: { [weak self] in self?.saveStatus.blocksUpdate ?? false },
            skill: { [weak self] in self?.skills.review?.updateBlocker })
        let updates = UpdateCoordinator(updater: updater, settings: settings, window: window, model: model,
                                        blocker: quiet.blocker(for:))
        updates.onState = { [weak self] state in self?.statusItem.setUpdate(state) }
        updates.hasConversation = { [weak self] in self?.panel.model.messages.isEmpty == false }
        updates.refreshRecording = { [weak self] in await self?.refreshRecording() }
        updates.refreshSkillSheet = { [weak self] in _ = await self?.skills.review?.sheets?.isGone() }
        updates.hasPendingSettingsSave = { [weak self] in self?.saveMonitor?.hasPendingChanges ?? false }
        updates.cancelSettingsSaveWait = { [weak self] in self?.saveMonitor?.cancelPendingWait() }
        updates.waitForSettingsSave = { [weak self] isCancelled in
            await self?.saveMonitor?.waitForPendingSave(isCancelled: isCancelled) ?? .saved
        }
        self.updates = updates
        updates.start()
    }

    /// Where the bar and the orb are, for small windows that open by themselves.
    private func taken(in visible: CGRect) -> [CGRect] {
        UpdatePlacement.taken(in: visible, bar: panel.barFrame, anchor: panel.model.anchor,
                              orb: orb.isOrbOnScreen ? orb.orbFrame : nil)
    }

    private func startAgents() {
        guard let agents else { return }
        addRemoteAccess(to: agents.connections)
        agents.card.taken = { [weak self] in self?.taken(in: $0) ?? [] }
        agents.connections.$card.map { $0 != nil }.removeDuplicates()
            .sink { [weak self] in self?.statusItem.setPairing($0) }
            .store(in: &cancellables)
        // One question at a time: a code comes up only after the one in the bar is answered.
        panel.model.objectWillChange.receive(on: DispatchQueue.main)
            .compactMap { [weak self] _ in self?.panel.hasPendingConfirmation }.removeDuplicates()
            .sink { [weak agents] in agents?.connections.holdCards($0) }
            .store(in: &cancellables)
        agents.start()
    }

    private func addRemoteAccess(to connections: MCPConnections) {
        let busy = TaskStartBusy(gate: agentStarts.gate, connections: connections,
                                 isClipUnderWay: { [weak self] in (self?.astraClip?.status ?? .idle) != .idle },
                                 isReadingAloud: { [weak self] in self?.speaker.isSpeaking ?? true },
                                 isTryingMicrophone: { MicrophoneCheck.shared.phase != .idle })
        connections.addRemoteAccess(settings: settings, host: RemoteAccess.Host(
            modelObstacle: { [weak self] in
                guard let self else { return .modelNotReady }
                return TaskModel.obstacle(agent: self.agent, configured: self.settings.model, mayStart: self.modelMayStartNow)
            },
            mayControl: { [weak self] in self?.permissions.state(.accessibility) == .granted },
            isBusy: { [weak self] in busy.isBusy || self?.executor.canBeginAgentTask != true },
            show: { [weak self] in self?.settingsWindow.selectSection($0) },
            watchInput: { [weak self] in
                self?.activity.watchesRealInput = $0
                return self?.activity.isWatchingRealInput ?? false
            },
            sinceInput: { [weak self] in self?.activity.secondsSinceInput ?? 0 },
            presence: { LiveSystemPresence.readLive() },
            observeAway: { AwayObserver(onReasonChange: $0, onAway: {}) },
            keepScreenOn: { ScreenAwake.keep() },
            now: { MCPClock.now() },
            date: { Date() },
            sleep: { try? await Task.sleep(for: $0) }))
        guard let remote = connections.remote else { return }
        let taskHost = RemoteTasks.Host(setPlace: { [weak self] place in
            self?.perception.taskPlace = place
            self?.executor.taskPlace = place
        }, picture: { [weak self] in self?.perception.taskFrames.answer($0) ?? .none(.off) })
        connections.addTasks(agent: agent, host: taskHost, listening: panel.model.$isListening.eraseToAnyPublisher()) { [weak self] status in
            self?.panel.model.remoteTask?.state = status.state
        }
        uiFanout.remoteApp = { [weak self] in self?.agent.agentTask?.app.name }
        activity.onRealInput = { [weak remote] in remote?.noteInput() }
        orb.follow(remote)
        panel.model.onTurnOffAccess = { [weak remote] in remote?.turnOff() }
        remote.$status.sink { [weak self] in
            self?.statusItem.setAccess($0)
            self?.panel.model.remoteAccess = $0
        }.store(in: &cancellables)
    }

    /// Hyperglide hears nothing of a recording started or finished in Screen Studio's own window. Only reads the state, and
    /// only over the loopback address.
    private func refreshRecording() async {
        let isRecording = await recordingProbe.readIsRecording()
        if isRecording == false, !localCommands.isBusy { studio.isRecording = false }
        isRecordingElsewhere = isRecording == true
    }

    // MARK: Panel

    private func showPanel() {
        panel.focusInput()
        codexStartupCheck?.checkIfNeeded()
        prewarmAgentIfReady()
        if modelMayStartNow { session.warmUp() }
        refreshSetupHintIfStale()
    }

    /// Opens the bar on a manual launch after finished onboarding without stealing keyboard focus.
    private func showPanelWithoutFocus() {
        panel.show()
        codexStartupCheck?.checkIfNeeded()
        prewarmAgentIfReady()
        if modelMayStartNow { session.warmUp() }
        refreshSetupHintIfStale()
    }

    private func prewarmAgentIfReady() {
        guard modelMayStartNow else { return }
        claudeStartup.prewarmIfReady(usesClaudeCode: settings.effectiveAgentUsesClaudeCode)
    }

    /// `agent.mayStartAI` for the active model now: nothing is launched or warmed up for a model that may not start.
    private var modelMayStartNow: Bool {
        let current = settings.agentSettings(keys: apiKeys)
        return current.aiActivated && startGate.refusal(current, settings: settings, keys: apiKeys) == nil
    }

    /// The global shortcut. Hides the panel only when it already has the keyboard; when it is on
    /// screen but unfocused (the agent or the user clicked into another app), the user wants to type.
    /// A pending confirmation is never hidden this way (hiding declines it): the bar is focused instead.
    private func togglePanel() {
        if panel.isVisible && panelIsKey && !panel.hasPendingConfirmation {
            panel.hide()
        } else {
            showPanel()
        }
    }

    /// Every stop (the bar's Stop, Esc twice anywhere, the menu's Stop Task) goes through here. The bar stays open. The
    /// agent's task and a local command are stopped together, with their questions (`SpeechAndStopCoordinator.stop`).
    private func stopTask() {
        panel.cancelSkillLaunch()
        standbyCoordinator?.interruptActiveCommand()
        panel.cancelStandbyConsent()
        speechAndStopCoordinator.stop()
        skills.review?.model?.stopRun()
    }

    /// Whether the command panel is the key window (not the card under the orb, which may be key too).
    private var panelIsKey: Bool {
        panel.hasKeyboard
    }

    private func newConversation() {
        guard !agent.phase.isBusy, !panel.hasPendingConfirmation else {
            if agent.phase.isBusy {
                panel.showLocalFeedback(LocalCommandRouter.Messages.busyNewConversation, error: true)
            }
            return
        }
        localCommands.supersedeInterpretation()
        if localCommands.isBusy {
            panel.showLocalFeedback(LocalCommandRouter.Messages.busy, error: true)
            return
        }
        speaker.stop()
        if !isAstraClipCapturing { supersedeAstraClip() }
        agent.newConversation()
        panel.clearConversation()
        overlay.clearAnnotations()
        overlay.hideAgentCursor()
        panel.setLiveTranscript(nil)
    }

    private func showOnboardingFromMenu() {
        let target = OnboardingLaunchPolicy.menuAction(for: settings).targetStep
        showOnboarding(startingAt: target)
    }

    private func showOnboarding(startingAt page: OnboardingPage? = nil) {
        // Already open, perhaps with a key typed in: never replaced by a fresh one.
        if let onboarding, onboarding.isOpen { return onboarding.show() }
        let target = page ?? OnboardingLaunchPolicy.menuAction(for: settings).targetStep
        let controller = OnboardingWindowController(
            settings: settings,
            initialPage: target,
            // A choice about to be made: the path as given, confirmed by `claude auth status` only.
            claudeCheck: { path in await ClaudeCLI.status(override: path, exactPath: true) },
            permissions: permissions,
            hotKeyName: settings.hotKey.displayName,
            saveStatus: saveStatus,
            permissionCard: permissionCard,
            screenRelaunchState: screenRelaunchState,
            onRelaunchApp: { [weak self] in
                guard let self else { return }
                // Before anything is stopped, so a no leaves everything as it was.
                guard QuitConfirmationCoordinator.mayEndHandover(of: self.skills.review) else { throw PermissionRelaunchError.keptByUser }
                self.prepareForRelaunch()
                let draftStore = PendingBarDraftStore.defaultStore()
                let saved = draftStore?.save(self.panel.model.input) ?? false
                do {
                    try self.permissions.relaunchApp()
                } catch {
                    if saved { draftStore?.clear() }
                    throw error
                }
            },
            voiceModel: VoiceModelStore.shared,
            trialGate: trialGate,
            onWillBeginTrialVoice: { [weak self] in
                guard let self, !self.isAstraClipCapturing else { return false }
                self.speaker.stop()
                self.claimTrialVoiceLease()
                DispatchQueue.main.async { [weak self] in
                    guard let self, !(self.onboarding?.isTrialVoiceActive ?? false) else { return }
                    self.releaseTrialVoiceLease()
                }
                return true
            }
        )
        controller.onFinish = { [weak self] in
            guard let self else { return }
            self.releaseTrialVoiceLease()
            self.trialLeaseCancellable = nil
            self.microphoneIndicator.observeTrial(nil)
            self.onboarding = nil
            self.orb.start()
            if !self.agent.phase.isBusy {
                // Screen Recording may have just been granted: restart capture when no task is running.
                self.perception.stop()
                self.perception.start()
                self.showPanel()
            }
            Task { await self.refreshClaudeStatus() }
        }
        controller.onSkipSetup = { [weak self] in
            guard let self else { return }
            self.releaseTrialVoiceLease()
            self.trialLeaseCancellable = nil
            self.microphoneIndicator.observeTrial(nil)
            self.onboarding = nil
            self.orb.start()
            Task { await self.refreshClaudeStatus() }
        }
        onboarding = controller
        microphoneIndicator.observeTrial(controller.trialMicrophoneListeningPublisher)
        trialLeaseCancellable = controller.trialMicrophoneListeningPublisher
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] active in
                MainActor.assumeIsolated {
                    if !active { self?.releaseTrialVoiceLease() }
                }
            }
        controller.show(startingAt: target)
    }

    private func stopFromStatusMenu() {
        _ = onboarding?.cancelTrialVoiceIfActive()
        panel.stopFromOutside()
    }

    private func requestUserQuit() {
        guard let sheets = skills.review?.sheets, sheets.mayBeOpen else { return quitCoordinator.requestUserQuit() }
        // Looks again first, so a sheet the user has closed since isn't asked about.
        Task {
            _ = await sheets.isGone()
            quitCoordinator.requestUserQuit()
        }
    }

    /// Closes any active microphone (bar push-to-talk, conversation, or wizard trial) and speech output
    /// before relaunching the process so the microphone never stays open during shutdown.
    private func prepareForRelaunch() {
        speaker?.stop()
        _ = onboarding?.cancelTrialVoiceIfActive()
        trialGate.trialDidClose()
        cancelVoice()
        speech?.stop()
        standbyCoordinator?.shutdown()
        voiceStandbyBridge?.shutdown()
    }

    /// Restores a one-shot command bar draft saved before a Screen Recording relaunch.
    /// Puts the text into the input field only (never submits it) and consumes the file.
    @discardableResult
    static func restorePendingBarDraft(
        from store: PendingBarDraftStore?,
        into panel: CommandPanelController
    ) -> String? {
        guard let restoredDraft = store?.consume() else { return nil }
        panel.preserveDraftIfEmpty(restoredDraft)
        return restoredDraft
    }

    /// Saves the current command bar draft on process termination (e.g. macOS "Quit & Reopen") when
    /// Screen Recording settings were opened in this session and macOS still reports it ungranted.
    /// Uses the same secret rejection and 10-minute TTL as `PendingBarDraftStore`.
    @discardableResult
    static func savePendingBarDraftOnTerminateIfNeeded(
        screenRelaunchState: ScreenPermissionRelaunchState,
        permissions: PermissionsProviding,
        draftText: String,
        store: PendingBarDraftStore?
    ) -> Bool {
        guard screenRelaunchState.openedSettingsWithoutGrant,
              !permissions.accessStatus(.screenRecording).isGranted else {
            return false
        }
        guard !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return store?.save(draftText) ?? false
    }

    /// Builds the app's `AwayObserver` so screen lock, display sleep, and session switch both
    /// reset voice state and close the floating Permission Card immediately.
    static func makeAwayObserver(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        lockCenter: DistributedNotificationCenter = .default(),
        lockEvent: Notification.Name = AwayObserver.screenLocked,
        unlockEvent: Notification.Name = AwayObserver.screenUnlocked,
        onResetVoice: @escaping @MainActor () -> Void,
        onReasonChange: (@MainActor (StandbyPauseReason, Bool) -> Void)? = nil,
        permissionCard: PermissionCardController?
    ) -> AwayObserver {
        AwayObserver(workspaceCenter: workspaceCenter, lockCenter: lockCenter, lockEvent: lockEvent,
                     unlockEvent: unlockEvent, onReasonChange: onReasonChange) { [weak permissionCard] in
            onResetVoice()
            permissionCard?.close()
        }
    }

    private func showLicenses() {
        let controller = licensesWindow ?? LicensesWindowController()
        licensesWindow = controller
        controller.show()
    }

    private func refreshClaudeStatus() async {
        guard settings.isAIActivated else {
            recordStatusCheck(nil)
            setSetupHint(
                L10n.tr("app.hint.choose_ai"),
                actionTitle: L10n.tr("bar.hint.choose_ai"),
                action: { [weak self] in self?.openAISetup() }
            )
            return
        }
        if let preset = settings.apiPreset {
            // The key and address are asked again before every task (`startGate`): nothing to remember of them here.
            recordStatusCheck(nil)
            if let problem = settings.apiSetupProblem(keys: apiKeys, menubarHint: true) {
                let repair = settings.apiKeyRepair(keys: apiKeys)
                setSetupHint(problem, actionTitle: repair?.title,
                             actionHintKey: repair?.hintKey ?? CommandPanelController.opensAISettingsHintKey,
                             action: repair.map { repair in { [weak self] in self?.repairAPIKey(repair) } })
                return
            }
            // The active Codex without a confirmed account keeps its "Check account" (the rule of `startGate`).
            if preset.backend == .codex, syncCodexAccountHint() { return }
            setSetupHint(nil)
            if preset.backend == .openCode {
                let model = settings.model
                let revision = setupHintRevision
                if await OpenCodeCLI.resolve() == nil, settings.model == model {
                    applyStatusCheck(L10n.tr("app.hint.opencode_missing"), since: revision)
                } else if settings.model == model, modelMayStartNow {
                    session.warmUp() // Start OpenCode now: its first launch takes a moment.
                }
                return
            }
            if preset.isLocal { await checkLocalServer(preset) }
            return
        }
        let model = settings.model
        let path = settings.claudePath
        let revision = setupHintRevision
        claudeShelfInterpreter?.syncConfiguration()
        await claudeStartup.waitForLookup()
        let status = await ClaudeCLI.status(override: path)
        // The lookup can take seconds; a provider, path or skip chosen meanwhile has its own hint, and a late answer
        // about the previous configuration never replaces it.
        guard settings.model == model, settings.claudePath == path, settings.isAIActivated,
              settings.apiPreset == nil else { return }
        claudeShelfInterpreter?.syncConfiguration()
        let problem = !status.isInstalled ? L10n.tr("app.hint.claude_missing")
            : !status.loggedIn ? L10n.tr("app.hint.claude_signed_out") : nil
        let currentClaudeMark = HandoverAccountMark.currentClaude()
        let claudeAccountChanged = lastKnownClaudeAccountMark.map {
            !$0.continues(to: currentClaudeMark, allowInitialCodexRead: false)
        } ?? false
        lastKnownClaudeAccountMark = currentClaudeMark
        if !status.loggedIn || claudeAccountChanged {
            agent.clearPlanLimit(for: .claude)
            settings.demoteHandoverAutoToAskIfMatches(providerID: AppSettings.claudeProviderID, addressChanged: false)
            agent.noteAutomaticSuccessorIdentities()
        }
        applyStatusCheck(problem, since: revision)
    }

    /// A status check's answer, unless something newer was said since it started (`revision`, e.g. an activation):
    /// a late "not ready" never comes back over it; a late "ready" still clears what stood against the model.
    private func applyStatusCheck(_ problem: String?, since revision: UInt64) {
        let isLatest = setupHintRevision == revision
        guard isLatest || problem == nil else { return }
        recordStatusCheck(problem)
        if isLatest { setSetupHint(problem) }
    }

    /// Any activation, the model already active included, follows a check that passed (`AppSettings.onModelActivated`):
    /// an older "not ready" answer and its hint no longer stand, and a check still under way can't bring them back.
    private func modelActivated() {
        recordStatusCheck(nil)
        setSetupHint(nil)
        agent.handleManualModelSelection(providerID: settings.providerID)
        agent.noteAutomaticSuccessorIdentities()
        connectionMayHaveChanged() // At once, not after the settings' debounce: a task may follow right away.
    }

    /// The bar's way to Codex's account in Settings; nothing opens by itself.
    private func showCodexAccountHint(_ message: String) {
        let target = SettingsAITarget.provider(ModelPreset.codex.id)
        setSetupHint(message, actionTitle: L10n.tr("codex.status.check"),
                     action: { [weak self] in self?.openAISetup(target: target) })
    }

    private var showsCodexAccountHint: Bool { panel.model.setupHintActionTitle == L10n.tr("codex.status.check") }

    /// What the bar says of the active Codex's account follows `startGate`'s rule, without a request: "Check account"
    /// while it isn't confirmed; once it is, that hint goes (and only that one). Returns whether the hint is shown.
    @discardableResult
    private func syncCodexAccountHint() -> Bool {
        if let refusal = startGate.refusal(settings.agentSettings(forModel: settings.model, keys: apiKeys),
                                           settings: settings, keys: apiKeys),
           refusal.repair == .codexAccount {
            showCodexAccountHint(refusal.message)
            return true
        }
        if showsCodexAccountHint, CodexMedia.accountBinding(startGate.codexAccount()) != nil { setSetupHint(nil) }
        return false
    }

    /// Codex's account was read or changed: the shown conversation and the bar's account hint follow. Another
    /// repair the bar offers stays.
    private func codexAccountChanged() {
        let snapshot = CodexAccountTracker.shared.snapshot
        if snapshot.status != .chatGPT || snapshot.continuity == .changed || snapshot.continuity == .uncertain {
            agent.clearPlanLimit(forProviderID: ModelPreset.codex.id)
            settings.demoteHandoverAutoToAskIfMatches(providerID: ModelPreset.codex.id, addressChanged: false)
        }
        agent.noteAutomaticSuccessorIdentities()
        connectionMayHaveChanged()
        guard settings.isAIActivated, settings.apiPreset?.backend == .codex,
              !showsSetupHint || showsCodexAccountHint else { return }
        syncCodexAccountHint()
    }

    /// Another account or key of the same service, noticed between tasks: what was said with the earlier one leaves
    /// the bar now, not only at the next task (`mayRepeatWhatIsShown` clears only what may belong to it). A task in
    /// progress ends on its own; another service picked on purpose keeps the bar until the next task.
    private func connectionMayHaveChanged() {
        guard !agent.phase.isBusy else { return }
        let now = settings.agentSettings(keys: apiKeys).connection
        defer { lastSeenConnection = now }
        guard let before = lastSeenConnection, let now, before.provider == now.provider,
              !ConnectionIdentity.continues(before, now) else { return }
        _ = agent.mayRepeatWhatIsShown()
    }

    /// What the last status check found for the configured connection, for `agent.mayStartAI`.
    private func recordStatusCheck(_ problem: String?) {
        startGate.recordCheck(problem, for: settings.agentSettings(forModel: settings.model, keys: apiKeys))
    }

    private func setSetupHint(_ hint: String?, actionTitle: String? = nil,
                              actionHintKey: String = CommandPanelController.opensAISettingsHintKey,
                              action: (() -> Void)? = nil) {
        setupHintRevision &+= 1 // A local server check started before this no longer owns the hint.
        showsSetupHint = hint != nil
        panel.setSetupHint(hint, actionTitle: actionTitle, actionHintKey: actionHintKey, action: action)
    }

    private func repairAPIKey(_ repair: APIKeyRepair) {
        guard let id = settings.apiPreset?.id else {
            if repair == .enterKey { openAISetup(target: .overview) }
            return
        }
        repairKey(repair, provider: id)
    }

    /// The key of `id`, the active service or one just picked: entered in its settings, or read again.
    private func repairKey(_ repair: APIKeyRepair, provider id: String) {
        switch repair {
        case .enterKey:
            openAISetup(target: .provider(id))
        case .retryRead:
            apiKeys.retry(id)
            if settings.apiPreset?.id == id {
                Task { await refreshClaudeStatus() } // Gone, the same again, or "enter key" when there is none.
            } else {
                setSetupHint(nil) // Read again: picking the model again checks it.
            }
        }
    }

    private func openAISetup(target: SettingsAITarget = .overview) {
        settingsWindow.openAI(target)
    }

    /// Blocks AI prompts when AI is not activated yet or the model may not start (`startGate`), without losing typed
    /// text, voice transcripts, or newer drafts. Nothing is sent again by itself once it is fixed.
    private func handleAISetupRequired(for instruction: String) {
        // Refused after the task had begun (it waited for the CLI): it ends as Stopped, never as Done.
        if agent.phase.isBusy { panel.noteStopRequested() }
        cancelVoiceForBlockedAI()
        panel.clearVoiceTranscribing()
        let refusal = startGate.refusal(settings.agentSettings(keys: apiKeys), settings: settings, keys: apiKeys)
        // A picked model is checked, or Codex's account, unread since launch, is checked now: nothing goes out or is
        // promised, the words wait in the field and are never sent by themselves.
        if refusal?.repair == .waitForCheck
            || (refusal?.repair == .codexAccount && codexStartupCheck?.checkIfNeeded() == true) {
            if !panel.holdDraftWhileCheckingModel(instruction) { panel.preserveDraftIfEmpty(instruction) }
            return
        }
        panel.preserveDraftIfEmpty(instruction)
        guard settings.isAIActivated else {
            setSetupHint(
                L10n.tr("app.hint.choose_ai"),
                actionTitle: L10n.tr("bar.hint.choose_ai"),
                action: { [weak self] in self?.openAISetup() }
            )
            openAISetup()
            return
        }
        guard let refusal else { return }
        showRepair(for: refusal)
    }

    /// The hint and settings that fix what keeps the active model from starting.
    private func showRepair(for refusal: ModelStartGate.Refusal) {
        switch refusal.repair {
        case .waitForCheck:
            return
        case .key(let repair, let id):
            setSetupHint(refusal.message, actionTitle: repair.title, actionHintKey: repair.hintKey,
                         action: { [weak self] in self?.repairKey(repair, provider: id) })
            // A key the Keychain didn't give is read again from the hint; a missing one is entered in Settings.
            if repair == .enterKey { repairKey(repair, provider: id) }
        case .codexAccount:
            showCodexAccountHint(refusal.message)
            openAISetup(target: .provider(ModelPreset.codex.id))
        case .provider(let id), .recheck(let id):
            setSetupHint(refusal.message, actionTitle: L10n.tr("bar.hint.choose_ai"),
                         action: { [weak self] in self?.openAISetup(target: .provider(id)) })
            openAISetup(target: .provider(id))
            // The answer may be old: checked again when due (at most every few seconds), never on every prompt.
            if case .recheck = refusal.repair { refreshSetupHintIfStale() }
        }
    }

    private func cancelVoiceForBlockedAI() {
        pttOpenedPanel = false
        activeTranscribingHideIfEmpty = false
        if isVoiceCaptureActive {
            cancelVoice()
        } else {
            speech.cancelPendingDeliveries()
            panel.setListening(false)
            panel.setLiveTranscript(nil)
            panel.clearVoiceTranscribing()
        }
    }

    /// While a setup hint is shown, re-checks it (at most every few seconds) when the panel opens or a task
    /// ends, so a hint like "Ollama isn't reachable" goes away once the server runs, without waiting for a
    /// settings change.
    private func refreshSetupHintIfStale() {
        guard showsSetupHint else { return }
        let now = ContinuousClock.now
        if let last = lastHintRefresh, last.duration(to: now) < .seconds(5) { return }
        lastHintRefresh = now
        Task { await refreshClaudeStatus() }
    }

    // MARK: API models

    /// Configuration for the selected API model (any provider preset, with the user's base URL and
    /// screenshot choice), or nil when a Claude Code model is selected. The key comes from the Keychain
    /// (cached in memory).
    private func apiModelConfig() -> HTTPModelConfig? {
        settings.selectedAPIConfig(forModel: settings.model, keys: apiKeys)
    }

    /// The HTTP backend's configuration. A new conversation (the router starting or restarting the backend)
    /// takes the selected model. Turns of a running task keep the provider, server and model the conversation
    /// started with, even if others were picked meanwhile (`APIConnectionPin`): AgentController switches only
    /// between tasks, and the history (screenshots included) belongs to the old connection. Throws when the
    /// key doesn't belong to the address.
    private func httpSessionConfig() throws -> HTTPModelConfig? {
        try launchedAPI.config(settings: settings, keys: apiKeys, isLaunching: session.isLaunchingAPI,
                               isBusy: agent.phase.isBusy)
    }

    /// A local server (Ollama, LM Studio) at its built-in address on this Mac that isn't running gets a hint now
    /// rather than an error on the first task. An address the user entered is listed only on request, never here.
    /// A late answer is dropped once the hint was set again (a newer check, retry or decision) or the provider,
    /// address, key, model or activation changed, even back to the same model name.
    private func checkLocalServer(_ preset: ModelPreset) async {
        guard let check = settings.automaticLocalServerCheck(keys: apiKeys), let config = apiModelConfig() else { return }
        let hintRevision = setupHintRevision
        do {
            _ = try await HTTPModelSession.listModels(config)
        } catch {
            guard setupHintRevision == hintRevision,
                  settings.automaticLocalServerCheck(keys: apiKeys) == check else { return }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            let hint = L10n.format("app.hint.local_unreachable", preset.localizedTitle, message)
            recordStatusCheck(hint)
            setSetupHint(hint)
        }
    }

    // MARK: Claude binary

    /// The session's launch configuration. Never blocks: it uses the path override, cache, or a
    /// well-known install (`stat` only). Otherwise it starts a background lookup and returns nil;
    /// the lookup pre-warms the agent once it finds Claude Code.
    private func claudeLaunchConfig() -> ClaudeLaunchConfig? {
        var agentSettings = settings.agentSettings
        guard let path = claudeStartup.knownPath(override: agentSettings.claudePath) else {
            claudeStartup.locateInBackground(override: agentSettings.claudePath)
            return nil
        }
        // An executable override makes ClaudeCLI skip auto-detection.
        agentSettings.claudePath = path
        return ClaudeCLI.makeLaunchConfig(settings: agentSettings)
    }

    private func wireLocalCommands() {
        notes.onAttachToT3 = { [weak self] in
            guard let self else { return }
            let request = "Wklej screen z półki do nowego wątku w T3 Code"
            self.agent.endAgentTask(.userActive)
            _ = self.localCommands.handle(request, agentBusy: self.agent.phase.isBusy, target: self.commandTargets.target())
        }
        panel.model.onOpenNotes = { [weak self] in
            guard let self else { return }
            self.agent.endAgentTask(.userActive)
            _ = self.localCommands.handle("Pokaż półkę", agentBusy: self.agent.phase.isBusy,
                                          target: self.commandTargets.target())
        }
        studio.onClearDrawings = { [weak self] in self?.overlay.clearAnnotations() }
        studio.isActivePublisher.sink { [weak self] active in
            self?.panel.setPresentationMode(active)
            if active {
                self?.speaker.stop()
                self?.cue.stop()
            }
        }.store(in: &cancellables)
        let control = ScreenStudioControl()
        control.onRecordingStatus = { [weak self] in self?.studio.isRecording = $0 }
        localCommands = LocalCommandRouter(settings: settings,
            confirmAnswer: { [weak self] question, answer in
                guard let self else { return false }
                return await self.panel.agentConfirm(question, answer: answer, prompt: nil, source: .app)
            },
            hideBar: { [weak self] in self?.panel.hide() },
            openSettings: { [weak self] in
                // A typed command returns focus to the previous app at the end of the current event.
                DispatchQueue.main.async { self?.settingsWindow.show() }
            },
            clearDrawings: { [weak self] in self?.overlay.clearAnnotations() },
            newConversation: { [weak self] in self?.newConversation() },
            setRecording: { [weak self] in self?.studio.isRecording = $0 },
            setConversation: { [weak self] in self?.setConversation($0) },
            setStandby: { [weak self] in self?.standbyCoordinator?.requestStandby($0) },
            feedback: { [weak self] text, error in self?.panel.showLocalFeedback(text, error: error) },
            onMissingPermission: { [weak self] requirement, instruction in
                self?.missingPermissionCoordinator.handle(requirement, instruction: instruction)
            },
            actions: .live(screenStudio: control, notes: notes),
            keys: apiKeys,
            // A model the one activation rule refused: handled as a refused pick from the bar.
            openAISetup: { [weak self] target, problem in self?.modelChoiceFailed(problem, target: target) },
            shouldHideBarOnRecordingStart: { [weak self] in
                !(self?.studio.showCommandBarInCapture ?? false)
            },
            interpretation: ShelfInterpretationSource(
                contents: { [notes] in try await notes.interpretationContents() },
                channel: { [weak self] in self?.shelfInterpretationChannel() }))
    }

    /// The way to the active model for one request about the Shelf, outside the agent and its session.
    private func shelfInterpretationChannel() -> ShelfInterpretationChannel? {
        let claude: ClaudeShelfInterpreter?
        if settings.usesClaudeCode, claudeShelfLaunchConfig() != nil {
            let instance = claudeShelfInterpreter ?? ClaudeShelfInterpreter(configProvider: { [weak self] in
                self?.claudeShelfLaunchConfig()
            })
            claudeShelfInterpreter = instance
            claude = instance
        } else {
            claude = nil
        }
        return settings.shelfInterpretationChannel(keys: apiKeys, urlSession: interpretationSession,
                                                   claudeInterpreter: claude) { [weak self] in
            self?.mayInterpretNow ?? false
        }
    }

    /// Launch settings for the disposable Claude CLI interpretation process (fixed prompt, user's selected model).
    /// Uses only an already known CLI path; never triggers background lookup or `agent.prewarm()`.
    /// Disabled whenever a handover or substitution is active so Shelf entries never go to a substitute.
    private func claudeShelfLaunchConfig() -> ClaudeShelfLaunchConfig? {
        guard settings.usesClaudeCode, settings.modelInterpretsCommands,
              !settings.isAgentSubstituted, !(agent?.isSubstitutedOrHandingOver ?? false) else { return nil }
        guard let path = claudeStartup.knownPath(override: settings.claudePath) else { return nil }
        let model = settings.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { return nil }
        return ClaudeShelfLaunchConfig(executablePath: path, model: model)
    }

    /// No task runs, no handover or substitution is active, no question waits, and a task could start now (`agent.mayStartAI`).
    private var mayInterpretNow: Bool {
        !agent.phase.isBusy && !agent.isSubstitutedOrHandingOver && !settings.isAgentSubstituted
            && !panel.hasPendingConfirmation && !panel.hasPendingAppleSpeechConsent && modelMayStartNow
    }

    /// Stop, cancellation and Apple Speech consent (R6) across the app: Stop ends the task and a local command together,
    /// and a withdrawn yes for Apple Speech ends listening immediately.
    private func wireSpeechAndStop() {
        speechAndStopCoordinator = SpeechAndStopCoordinator(
            settings: settings, panel: panel, localCommands: localCommands,
            agentIsBusy: { [weak self] in self?.agent.phase.isBusy ?? false },
            stopAgent: { [weak self] in self?.agent.stop() },
            dropVoice: { [weak self] in self?.dropVoice() })
        // "Użyj tylko modelu na Macu" on the Apple Speech card (R6): the hold on the on-Mac model, or Settings → Głos.
        panel.onUseLocalSpeech = { [weak self] in
            guard let self else { return }
            self.speechAndStopCoordinator.useLocalSpeech(
                modelReady: { SpeechAndStopCoordinator.localModelReady($0, in: VoiceModelStore.shared) },
                openVoiceSettings: {
                    self.settingsWindow.selectSection(.voice)
                    self.settingsWindow.show()
                })
        }
    }

    /// Sends an instruction to the agent. If Claude Code is still being located (just after launch) and is needed to
    /// start, the agent waits for that itself, so that a stop or another choice of AI meanwhile counts. `target` is where
    /// the user worked when they gave it, for a local command. `begun`: for spoken words, the skill at work as they began.
    private func submitToAgent(_ input: String, source: InputSource, target: CommandTargetReading?, begun: SkillUtterance?) {
        PerfTrace.shared.submitted(voice: source == .voice, characters: input.count)
        localCommands.supersedeInterpretation() // Also when this request is refused below.
        if skillLauncher.dropsLateWords(input, begun: begun) {
            PerfTrace.shared.finish(PerfTrace.shared.takeSubmitted(.local), .refused)
            return
        }
        agent.endAgentTask(.userActive)
        panel.model.dismissFinishedRemoteTask()
        if handoverVoice.takes(input, source: source, card: speech.deliveredCard) { return }
        let answer = skillLauncher.interceptPriority(input, source: source)
        panel.cancelSkillLaunch()
        if answer == .sheetOpen, skillLauncher.waitsForSheet(keeping: input, goOn: { [weak self] in
            self?.submitToAgent(input, source: source, target: target, begun: begun)
        }) {
            PerfTrace.shared.finish(PerfTrace.shared.takeSubmitted(.local), .refused)
            return
        }
        if answer != .pass {
            PerfTrace.shared.finish(PerfTrace.shared.takeSubmitted(.local), answer == .held ? .refused : .stopped)
            return
        }
        if skillLauncher.interceptExplicitCommand(input, source: source, preserveDraft: panel.preserveDraftIfEmpty) {
            PerfTrace.shared.finish(PerfTrace.shared.takeSubmitted(.local), .refused)
            return
        }
        let text: String
        switch settings.commandRequest(for: input) {
        case .text(let expanded):
            text = expanded
        case .refused(let refusal): // Turned off, replaced or a shortcut that can't run: ends here, never at the model.
            panel.clearVoiceTranscribing()
            panel.preserveDraftIfEmpty(input)
            panel.showLocalFeedback(refusal, error: true)
            PerfTrace.shared.finish(PerfTrace.shared.takeSubmitted(.local), .refused)
            return
        }
        // An alias may never silently launch a skill.
        if skillLauncher.isSkillCommand(text) {
            panel.clearVoiceTranscribing()
            panel.preserveDraftIfEmpty(input)
            panel.showLocalFeedback(CommandPanelController.describeSkillRefusal(skillLauncher.isEnabled ? .aliasNotAllowed : .unavailable), error: true)
            PerfTrace.shared.finish(PerfTrace.shared.takeSubmitted(.local), .refused)
            return
        }
        // A spoken model choice is still checked (the router waits for it): free words would be turned away as
        // "busy" and lost. They wait in the field instead and listening stops; commands (help, Stop's cancel) go on.
        if localCommands.isBusy, LocalCommand.recognize(text) == nil, panel.holdDraftWhileCheckingModel(text) {
            PerfTrace.shared.finish(PerfTrace.shared.takeSubmitted(.local), .refused)
            cancelVoiceForBlockedAI()
            return
        }
        // A choice of model or level meets a clip still running, and the one activation rule refuses it; anything
        // else takes the bar and ends the clip quietly.
        if !LocalCommand.changesModelOrEffort(text) { supersedeAstraClip() }
        if localCommands.handle(text, agentBusy: agent.phase.isBusy, target: target,
                                isFromAssistantShortcut: settings.isAssistantShortcut(input),
                                preserveDraft: panel.preserveDraftIfEmpty) {
            panel.clearVoiceTranscribing()
            return
        }
        if source == .voice { panel.voiceCommitted(text) }
        orb?.willSubmit()
        agent.submit(text, source: source)
    }

    /// The command the user chose over a skill. It gets a new conversation and only its own words.
    private func startTaskAfterSkill(_ words: String, source: InputSource) {
        guard !agent.phase.isBusy, !localCommands.isBusy, !panel.hasPendingConfirmation else {
            panel.preserveDraftIfEmpty(words)
            panel.showLocalFeedback(LocalCommandRouter.Messages.busy, error: true)
            return
        }
        newConversation()
        submitToAgent(words, source: source, target: nil, begun: nil)
    }

    // MARK: Agent state

    private func watchForTakeover() {
        activity.agentActive = agent.phase.isBusy || isSkillActing
    }

    private func agentPhaseChanged(_ phase: AgentPhase) {
        // A task acts on the screen (it must not end up in a clip being recorded) and takes the bar: a clip
        // still being recorded or analyzed ends without a word, so its late description can't cover the task.
        if phase.isBusy {
            supersedeAstraClip()
            localCommands?.supersedeInterpretation() // A task repeated from the bar never goes through `submitToAgent`.
        }
        perception.updateCapture(phase: phase, policy: settings.screenshotPolicy)
        watchForTakeover()
        statusItem?.setBusy(phase.isBusy)
        overlay.setWorking(phase.isBusy && phase != .paused)
        switch phase {
        case .idle:
            overlay.hideAgentCursor()
            overlay.setExpiry(enabled: !settings.keepAnnotations)
            refreshSetupHintIfStale()
        case .error:
            overlay.hideAgentCursor()
            overlay.setExpiry(enabled: !settings.keepAnnotations)
            Task { await refreshClaudeStatus() }
        default:
            overlay.setExpiry(enabled: false)
        }
    }

    private func taskStarted() {
        overlay.clearAnnotations()
        lastSeenConnection = settings.agentSettings(keys: apiKeys).connection // What the bar shows is said on it.
    }

    // MARK: Voice

    private var isVoiceCaptureActive: Bool {
        speech.isListening || manualVoiceStarting || ptt.isListeningOrStarting || (onboarding?.isTrialVoiceActive ?? false)
    }

    private func wireSpeech() {
        speech.onPartial = { [weak self] text in
            guard let self else { return }
            self.panel.setLiveTranscript(self.skillGate.transcript(text, begun: self.speech.utteranceSkill))
        }
        speech.onUtterance = { [weak self] text in
            guard let self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.activeTranscribingHideIfEmpty = false
            self.panel.setLiveTranscript(nil)
            self.submitToAgent(trimmed, source: .voice, target: self.speech.deliveredTarget, begun: self.speech.deliveredSkill)
        }
        speech.onCommitEmpty = { [weak self] in
            guard let self else { return }
            self.panel.clearVoiceTranscribing()
            let shouldHide = self.activeTranscribingHideIfEmpty
            self.activeTranscribingHideIfEmpty = false
            if shouldHide && !self.agent.phase.isBusy && !self.panelIsKey && !self.panel.hasPendingConfirmation {
                self.panel.hide()
            }
        }
        speech.onLevel = { [weak self] level in self?.panel.setVoiceLevel(level) }
        speech.onError = { [weak self] message in
            guard let self else { return }
            self.voiceGate.claim()
            self.manualVoiceStarting = false
            self.pttOpenedPanel = false
            self.activeTranscribingHideIfEmpty = false
            self.handlePTTEffects(self.ptt.cancel())
            self.releasePTTLease()
            self.releaseConversationLease()
            self.panel.setListening(false)
            self.panel.setLiveTranscript(nil)
            self.panel.clearVoiceTranscribing()
            self.panel.agentError(message)
        }
    }

    /// Warm a previously installed model without starting a download at launch. Never blocks.
    private func prepareVoiceModelIfVoiceIsUsed() {
        VoiceModelStore.shared.select(settings.voiceAccuracy)
        guard settings.voiceModelLanguage != nil,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        VoiceModelStore.shared.prepare()
    }

    private func toggleVoice() {
        guard !trialGate.blocksBarVoice else { return }
        if isAstraClipCapturing {
            // The panel shows the clip as listening: its mic button stops the clip.
            cancelAstraClip(reset: false)
            return
        }
        if ptt.isSessionActive {
            handlePTTEffects(ptt.manualVoiceStoppedOrCommitted())
            return
        }
        if manualVoiceStarting {
            voiceGate.claim()
            manualVoiceStarting = false
            speech.stop()
            releaseConversationLease()
            panel.setListening(false)
            panel.setLiveTranscript(nil)
            return
        }
        if speech.isListening {
            // Send what was heard but not yet committed (the user may click off right after speaking).
            let result = speech.stopAndCommit()
            releaseConversationLease()
            if result == .empty { PerfTrace.shared.discardCapture() }
            panel.setListening(false)
            panel.setLiveTranscript(nil)
            if case .transcribing(let preview) = result, !agent.phase.isBusy {
                panel.beginVoiceTranscribing(preview: skillGate.transcript(preview, begun: speech.utteranceSkill) ?? "")
            }
        } else {
            // No listening while the card for Apple Speech (R6) waits: only its buttons answer it.
            // On a handover card, ⌃⌥D / ⌘D may still start listening to say "no"/"cancel"/"stop".
            guard !panel.hasPendingAppleSpeechConsent else {
                panel.focusInput()
                return
            }
            PerfTrace.shared.beginCapture(.conversation)
            // A clip still being analyzed goes on: what is said decides (`submitToAgent`), so a choice of model
            // meets it and is refused instead of ending it.
            speaker.stop()
            claimConversationLease()
            let token = voiceGate.claim()
            manualVoiceStarting = true
            activeTranscribingHideIfEmpty = false
            panel.clearVoiceTranscribing()
            panel.setListening(true)
            Task { [weak self] in
                guard let self else { return }
                do {
                    // A start superseded meanwhile (by push-to-talk, a second click, Esc) must not stop
                    // the recognizer: it may already belong to the newer session.
                    let speech = self.speech!
                    guard try await self.voiceGate.run(token, start: {
                        // Superseded before this task's turn (a withdrawn yes for Apple Speech, Esc, a hold): the
                        // listener is never asked, so a yes given again meanwhile starts nothing.
                        guard self.voiceGate.owns(token) else { return }
                        try await speech.start(mode: .continuous)
                    }, isListening: { speech.isListening }, stop: { speech.stop() }) else {
                        if self.voiceGate.owns(token) { self.releaseConversationLease() }
                        return
                    }
                    // Still ours, but a push-to-talk press is under way: it takes the microphone.
                    guard !self.ptt.isSessionActive else {
                        speech.stop()
                        self.releaseConversationLease()
                        return
                    }
                    self.manualVoiceStarting = false
                    self.panel.setListening(true)
                    if self.modelMayStartNow {
                        self.agent.prewarm()
                        self.session.warmUp() // The session may already be running: still open the API connection.
                    }
                } catch {
                    guard self.voiceGate.owns(token) else { return }
                    PerfTrace.shared.discardCapture()
                    self.manualVoiceStarting = false
                    self.releaseConversationLease()
                    self.panel.setListening(false)
                    // The recipient of the voice (R6) or a missing on-Mac model: the card or the field, not an error.
                    if self.speechAndStopCoordinator.voiceStartRefused(error) { return }
                    self.panel.agentError(error.localizedDescription)
                }
            }
        }
    }

    private func cancelVoice() {
        // A hold can begin while a clip is still being analyzed: one Stop ends both, or releasing the key would send it.
        if let astraClip, astraClip.status != .idle { cancelAstraClip(reset: false) }
        if ptt.isSessionActive {
            handlePTTEffects(ptt.cancel())
            return
        }
        if manualVoiceStarting || speech.isListening {
            PerfTrace.shared.discardCapture()
            voiceGate.claim()
            manualVoiceStarting = false
            speech.cancelPendingDeliveries()
            speech.stop()
            releaseConversationLease()
            panel.setListening(false)
            panel.setLiveTranscript(nil)
            panel.clearVoiceTranscribing()
        }
    }

    /// A withdrawn yes for Apple Speech (R6) ends the microphone's state immediately (`SpeechAndStopCoordinator`).
    /// Listening ends (a hold sends nothing, its pre-roll is erased), a start still under way never begins,
    /// and transcripts not yet delivered are dropped. An Astra clip is left alone: it only describes, never acts.
    private func dropVoice() {
        SpeechAndStopCoordinator.dropCapture(
            cancelHold: { ptt.cancel() },
            handle: { handlePTTEffects($0) },
            conversationActive: { manualVoiceStarting || speech.isListening },
            stopConversation: {
                PerfTrace.shared.discardCapture()
                speech.stop() // Also makes a start still waiting for the recognizer return without listening.
                panel.setListening(false)
            })
        voiceGate.claim()
        manualVoiceStarting = false
        pttOpenedPanel = false
        activeTranscribingHideIfEmpty = false
        speech.cancelPendingDeliveries()
        releasePTTLease()
        releaseConversationLease()
        // Whatever was read above: the listener may have ended its session first (a withdrawn yes for Apple Speech), and
        // the bar must not go on showing a microphone. A clip's row is separate and stays.
        panel.setListening(false)
        panel.setLiveTranscript(nil)
        panel.clearVoiceTranscribing()
    }

    private func cancelVoiceForModelChange() {
        MicrophoneCheck.shared.cancel()
        if isVoiceCaptureActive { cancelVoice() }
        speech.cancelPendingDeliveries()
        panel.clearVoiceTranscribing()
    }

    private func resetVoiceWhenAway() {
        MicrophoneCheck.shared.cancel()
        localCommands.cancel()
        // The card for Apple Speech or Standby closes unanswered and asks again at the next attempt.
        panel.cancelAppleSpeechConsent()
        panel.cancelStandbyConsent()
        cue.stop()
        trialGate.resetAll()
        handlePTTEffects(ptt.resetAll())
        cancelAstraClip(reset: true)
        voiceGate.claim()
        manualVoiceStarting = false
        speech.cancelPendingDeliveries()
        speech.stop()
        releaseAllMicrophoneLeases()
        panel.setListening(false)
        panel.setLiveTranscript(nil)
        panel.clearVoiceTranscribing()
    }

    private func hotKeyPressed() {
        agent.endAgentTask(.userActive) // The microphone may open at once, before the bar listens.
        // A clip is taking the screen and sound: push-to-talk would record into it.
        guard !isAstraClipCapturing else { return }
        if panel.hasPendingConfirmation {
            // During a handover card, holding the shortcut still lets the user say "no"/"cancel"/"stop".
            if panel.hasPendingHandover && settings.pushToTalk {
                handlePTTEffects(ptt.hotkeyPressed(pttEnabled: true))
                return
            }
            panel.focusInput()
            return
        }
        handlePTTEffects(ptt.hotkeyPressed(pttEnabled: settings.pushToTalk))
    }

    /// ⌘D from any app.
    private func conversationShortcutPressed() {
        guard !trialGate.blocksBarVoice else { return }
        // A clip is taking the screen and sound, or a hold of the main shortcut has the microphone.
        guard !isAstraClipCapturing, !ptt.isSessionActive else { return }
        // The card for Apple Speech (R6) waits: the bar takes the keyboard, the microphone stays off.
        // On a handover card, ⌃⌥D may still start listening to say "no"/"cancel"/"stop".
        if panel.hasPendingAppleSpeechConsent { panel.focusInput(); return }
        if panel.hasPendingHandover {
            panel.show()
            toggleVoice()
            return
        }
        panel.toggleConversation()
    }

    /// „Włącz rozmowę” and „zakończ rozmowę”. On the next turn: the words arrive while the utterance they
    /// came in is still being finished (a released hold sets the bar to not listening after it). Voice claimed meanwhile
    /// (a withdrawn yes for Apple Speech, Esc, a new hold) cancels the command: it is never carried out late.
    private func setConversation(_ on: Bool) {
        let token = voiceGate.current
        DispatchQueue.main.async { [weak self] in
            guard let self, self.voiceGate.owns(token), !self.isAstraClipCapturing, !self.ptt.isSessionActive,
                  (self.manualVoiceStarting || self.speech.isListening) != on else { return }
            if on {
                self.panel.show()
                self.toggleVoice()
            } else {
                self.cancelVoice() // The command was the last thing to say.
            }
        }
    }

    private func hotKeyReleased() {
        handlePTTEffects(ptt.hotkeyReleased())
    }

    private func handlePTTEffects(_ effects: [PushToTalkEffect]) {
        for effect in effects {
            switch effect {
            case .scheduleHoldTimer(let sessionID):
                PerfTrace.shared.beginCapture(.ptt)
                PerfTrace.mark(.hotkeyDown)
                // Claim exclusive ownership at key-down so standby hands off (same device) or closes immediately.
                claimPTTLease()
                // A ⌘D start under way has the microphone; a reply being read aloud would be recorded.
                speech.preRoll(for: effect, allowed: !manualVoiceStarting && !speaker.isSpeaking)
                microphoneCoordinator?.discardUnusedHandoff()
                pttHoldTimer?.cancel()
                pttHoldTimer = Task { @MainActor [weak self] in
                    // The threshold runs from here, as with `sleep(for:)`: the target is read within it, not before it.
                    let end = ContinuousClock.now + PushToTalkTuning.holdThreshold
                    if !Task.isCancelled { self?.commandTargets.holdBegan(session: sessionID) }
                    do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
                    guard let self else { return }
                    self.pttHoldTimer = nil
                    self.handlePTTEffects(self.ptt.holdThresholdElapsed(sessionID: sessionID))
                }
            case .cancelHoldTimer:
                commandTargets.holdEnded(opensBar: effects.contains(.togglePanel))
                PerfTrace.shared.discardCapture() // A tap.
                speech.preRoll(for: effect, allowed: false)
                releasePTTLease()
                pttHoldTimer?.cancel()
                pttHoldTimer = nil
            case .togglePanel:
                togglePanel()
                commandTargets.tapEnded()
            case .beginListening(let sessionID):
                PerfTrace.mark(.holdElapsed)
                beginPTTListening(sessionID: sessionID)
            case .cancelListening:
                commandTargets.holdEnded()
                PerfTrace.shared.discardCapture()
                cancelPTTListening()
            case .commitListening:
                PerfTrace.mark(.hotkeyUp)
                commitPTTListening()
            }
        }
    }

    private func beginPTTListening(sessionID: UInt64) {
        // A clip took the screen and sound since the press: no listening into it.
        guard !isAstraClipCapturing else {
            PerfTrace.shared.discardCapture()
            _ = ptt.listeningFailed(sessionID: sessionID)
            commandTargets.holdEnded()
            speech.cancelPendingDeliveries()
            speech.stop() // The hold's pre-roll.
            releasePTTLease()
            return
        }
        // PTT takes priority over any active or starting continuous listening session.
        let token = voiceGate.claim()
        manualVoiceStarting = false
        if speech.isListening {
            speech.stop()
        }
        releaseConversationLease()
        voiceStandbyBridge?.ensurePTTLease(deviceUID: settings.voiceInputDeviceUID)
        pttSessionStartTask?.cancel()
        pttSessionStartTask = nil
        activeTranscribingHideIfEmpty = false

        speaker.stop()
        // A clip being analyzed goes on until the words decide (`submitToAgent`): a choice of model meets it and
        // is refused. If the clip opened the bar, push-to-talk now owns that and hides it again when nothing is said.
        pttOpenedPanel = !panel.isVisible || astraClipOpenedPanel
        astraClipOpenedPanel = false
        panel.clearVoiceTranscribing()
        panel.setLiveTranscript(nil)
        panel.setListening(true, pushToTalk: true)
        panel.show()
        if modelMayStartNow {
            agent.prewarm()
            session.warmUp()
        }

        pttSessionStartTask = Task { [weak self] in
            guard let self else { return }
            do {
                // A start cancelled and superseded by the next hold must not stop the newer session's listening.
                let speech = self.speech!
                guard try await self.voiceGate.run(token, start: {
                    // Superseded before this task's turn (a withdrawn yes for Apple Speech, a release): never asked.
                    guard self.voiceGate.owns(token) else { return }
                    try await speech.start(mode: .pushToTalk)
                }, isListening: { speech.isListening }, stop: { speech.stop() }) else {
                    if self.voiceGate.owns(token) { self.releasePTTLease() }
                    return
                }
                self.handlePTTEffects(self.ptt.listeningStarted(sessionID: sessionID))
                if self.ptt.state == .recording(sessionID: sessionID), self.studio.shouldPlayCues {
                    self.cue.play(.start)
                }
            } catch {
                guard !Task.isCancelled, self.voiceGate.owns(token) else { return }
                PerfTrace.shared.discardCapture()
                _ = self.ptt.listeningFailed(sessionID: sessionID)
                self.commandTargets.holdEnded()
                self.releasePTTLease()
                self.pttOpenedPanel = false
                self.panel.setListening(false)
                self.panel.setLiveTranscript(nil)
                // The recipient of the voice (R6) or a missing on-Mac model: the card or the field, not an error.
                if self.speechAndStopCoordinator.voiceStartRefused(error) { return }
                self.panel.agentError(error.localizedDescription)
            }
        }
    }

    private func cancelPTTListening() {
        cue.stop()
        pttSessionStartTask?.cancel()
        pttSessionStartTask = nil
        voiceGate.claim()
        speech.cancelPendingDeliveries()
        speech.stop()
        releasePTTLease()
        let shouldHide = pttOpenedPanel
        pttOpenedPanel = false
        activeTranscribingHideIfEmpty = false
        panel.setListening(false)
        panel.setLiveTranscript(nil)
        panel.clearVoiceTranscribing()
        if shouldHide && !agent.phase.isBusy && !panelIsKey && !panel.hasPendingConfirmation {
            panel.hide()
        }
    }

    private func commitPTTListening() {
        pttSessionStartTask?.cancel()
        pttSessionStartTask = nil
        voiceGate.claim()
        let shouldHideIfEmpty = pttOpenedPanel
        pttOpenedPanel = false

        let result = speech.stopAndCommit()
        releasePTTLease()
        if studio.shouldPlayCues { cue.play(.end) }
        panel.setListening(false)
        panel.setLiveTranscript(nil)

        switch result {
        case .empty:
            PerfTrace.shared.discardCapture()
            activeTranscribingHideIfEmpty = false
            panel.clearVoiceTranscribing()
            if shouldHideIfEmpty && !agent.phase.isBusy && !panelIsKey && !panel.hasPendingConfirmation {
                panel.hide()
            }
        case .committedSynchronously:
            activeTranscribingHideIfEmpty = false
        case .transcribing(let preview):
            activeTranscribingHideIfEmpty = shouldHideIfEmpty
            if !agent.phase.isBusy {
                panel.beginVoiceTranscribing(preview: skillGate.transcript(preview, begun: speech.utteranceSkill) ?? "")
            }
        }
    }

    // MARK: Astra clips

    private var isAstraClipCapturing: Bool {
        astraClip.map { AstraClipPolicy.isCapturing($0.status) } ?? false
    }

    /// Clips are recorded only while the shortcut is held (at most 10 s, enforced by the controller and by
    /// AstraCapture), sent on release, and the description goes to the panel and Speak replies: never to the
    /// agent, so nothing in it is ever run.
    private func setUpAstraClip() {
        astraClip = AstraClipController(
            isEnabled: settings.astraClipBlocker == nil,
            prompt: AstraClipPolicy.prompt,
            startCapture: { [weak self] in
                guard let self, let rules = self.perception.capture.rules else { throw CancellationError() }
                try await AstraClipPolicy.checkSkillBeforeCapture(sheets: self.skills.review?.sheets) { self.skillLauncher.hasStoppableWork }
                let capture = AstraCapture(rules: rules)
                self.astraCapture = capture
                try await capture.start()
            },
            finishCapture: { [weak self] in
                guard let capture = self?.astraCapture else { throw AstraCaptureError.notStarted }
                let clip = try await capture.finish()
                if self?.astraCapture === capture { self?.astraCapture = nil }
                return clip
            },
            cancelCapture: { [weak self] in
                self?.astraCapture?.cancel()
                self?.astraCapture = nil
            },
            rules: perception.capture.rules,
            // Bound at the press to the Codex account confirmed then (no account, nothing captured), and checked
            // again at the moment of sending: consent, model, Screenshots or Codex's Image input may have changed
            // while the key was held, and the change is only seen on the next main-queue turn.
            bindAnalysis: AstraClipPolicy.bindAnalysis(
                settings: settings,
                analyze: { [settings] account, prompt, frames, audioWAV in
                    // The level picked for Astra in the bar, read when the clip is sent.
                    let effort = settings.reasoningEffort(for: AppSettings.astraClipModelID)
                    return try await CodexMedia.analyze(prompt: prompt, frames: frames, audioWAV: audioWAV,
                                                        effort: effort, account: account)
                }),
            onSoundLeftOut: { [weak self] in
                // Only the title: the clip goes on and so does its clock.
                guard let self, self.isAstraClipCapturing, let status = self.astraClip?.status else { return }
                self.showAstraClipStatus(status)
            },
            onStatus: { [weak self] status in self?.astraClipStatusChanged(status) },
            onResult: { [weak self] text in self?.astraClipDescribed(text) },
            onError: { [weak self] error in self?.astraClipFailed(error) })
    }

    private func astraClipShortcutPressed() {
        guard let astraClip else { return }
        let refusal = AstraClipPolicy.refusal(settingsBlocker: settings.astraClipBlocker,
                                              agentBusy: agent.phase.isBusy || skillLauncher.hasStoppableWork,
                                              voiceActive: isVoiceCaptureActive || ptt.isSessionActive)
        if let refusal {
            panel.show()
            panel.agentError(refusal)
            return
        }
        // A picked model is still checked: no clip meanwhile; the bar shows the check and how to cancel it.
        guard settings.checkingModelID == nil else {
            panel.show()
            return
        }
        // No Codex account confirmed now: nothing is captured or sent. Unread since launch, it is checked now and the bar
        // shows it, for the next press; otherwise the bar leads to Codex's account in Settings.
        if CodexMedia.currentAccountBinding() == nil {
            if codexStartupCheck?.checkIfNeeded() == true {
                panel.show()
                return
            }
            astraClipNeedsCodexAccount(AstraClipPolicy.accountRefusal(CodexAccountTracker.shared.snapshot))
            return
        }
        speaker.stop() // The reply being read would end up in the clip's sound.
        astraClip.isEnabled = true
        astraClip.shortcutPressed()
    }

    private func astraClipShortcutReleased() {
        astraClip?.shortcutReleased()
    }

    /// The clip row follows the clip from the press to the description (however long the analysis takes);
    /// it never touches the microphone's listening or transcribing state, which may belong to dictation.
    private func astraClipStatusChanged(_ status: AstraClipController.Status) {
        voiceStandbyBridge?.handleAstraClipStatusChanged(status)
        if status == .recording { astraClipRecordingStartedAt = Date() }
        if status == .idle { astraClipRecordingStartedAt = nil }
        showAstraClipStatus(status)
        switch status {
        case .starting, .recording:
            if !panel.isVisible {
                astraClipOpenedPanel = true
                panel.show()
            }
        case .analyzing:
            break
        case .idle:
            // A description or an error follows at once and keeps the panel; a quick tap or a cancel
            // hides it again if the clip opened it.
            DispatchQueue.main.async { [weak self] in self?.hidePanelOpenedForClip() }
        }
    }

    private func showAstraClipStatus(_ status: AstraClipController.Status) {
        let shortcut = settings.astraClipHotKey?.displayName ?? L10n.tr("astra.shortcut_fallback")
        panel.setClipStatus(AstraClipPolicy.panelStatus(status, shortcut: shortcut, hasSound: astraClip?.hasSound ?? true,
                                                        recordingStartedAt: astraClipRecordingStartedAt))
    }

    private func hidePanelOpenedForClip() {
        guard astraClipOpenedPanel, astraClip?.status == .idle else { return }
        astraClipOpenedPanel = false
        if !agent.phase.isBusy && !isVoiceCaptureActive && !ptt.isSessionActive && !panelIsKey
            && !panel.hasPendingConfirmation {
            panel.hide()
        }
    }

    /// A task or dictation owns the bar now (they end the clip first; this is the backstop).
    private var astraClipWasSuperseded: Bool {
        agent.phase.isBusy || isVoiceCaptureActive || ptt.isSessionActive
    }

    /// The description, shown like a finished reply (with time to read it) and read aloud: text only,
    /// never put in the field or sent to the agent.
    private func astraClipDescribed(_ description: String) {
        let openedPanel = astraClipOpenedPanel
        astraClipOpenedPanel = false
        guard !astraClipWasSuperseded else {
            log.info("Astra clip description dropped: a task or dictation started meanwhile")
            return
        }
        let text = AstraClipPolicy.plainText(description)
        guard !text.isEmpty else {
            panel.show()
            panel.agentError(L10n.tr("astra.error.empty_description"))
            return
        }
        panel.showClipResult(AstraClipPolicy.displayText(text), autoShown: openedPanel)
        if !studio.isActive { speaker.speak(text) }
    }

    private func astraClipFailed(_ error: Error) {
        astraClipOpenedPanel = false
        guard !astraClipWasSuperseded else { return }
        if let captureError = error as? AstraCaptureError, captureError == .screenRecordingPermissionDenied {
            missingPermissionCoordinator?.handle(.screenRecording, instruction: nil)
            return
        }
        // Refused at the press without a confirmed account, or the account changed before or while it was sent.
        if clipNeedsCodexAccount(error) {
            astraClipNeedsCodexAccount((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            return
        }
        panel.show()
        panel.agentError(AstraClipPolicy.errorText(error))
    }

    private func clipNeedsCodexAccount(_ error: Error) -> Bool {
        if error is AstraClipPolicy.Blocked {
            return settings.astraClipBlocker == nil && CodexMedia.currentAccountBinding() == nil
        }
        switch error as? CodexFailure {
        case .accountChanged?, .accountChangedDuringTurn?, .notSignedIn?, .notChatGPTAccount?: return true
        default: return false
        }
    }

    /// A clip without a confirmed Codex account: said, with the way to Codex's account in Settings. Consent stays
    /// as it is and nothing is checked or sent from here.
    private func astraClipNeedsCodexAccount(_ message: String) {
        panel.show()
        panel.agentError(AstraClipPolicy.errorText(AstraClipPolicy.Blocked(message: message)))
        showCodexAccountHint(message)
    }

    /// Another task or dictation takes the bar: the clip ends (nothing more is sent, a late description is
    /// dropped) without hiding the bar or clearing anything on it, which now belongs to them.
    private func supersedeAstraClip() {
        releaseAstraClipLease()
        guard let astraClip, astraClip.status != .idle else { return }
        astraClipOpenedPanel = false
        astraClip.cancel()
        astraCapture?.cancel()
        astraCapture = nil
    }

    /// Esc, the mic button, a model or consent change, sleep, quit, a replaced shortcut: nothing is sent and a
    /// late description is dropped. `reset` also forgets a held key (its release may never come).
    private func cancelAstraClip(reset: Bool) {
        releaseAstraClipLease()
        guard let astraClip else { return }
        let wasActive = astraClip.status != .idle
        if reset { astraClip.reset() } else { astraClip.cancel() }
        astraCapture?.cancel()
        astraCapture = nil
        guard wasActive else { return }
        let shouldHide = astraClipOpenedPanel
        astraClipOpenedPanel = false
        if shouldHide && !agent.phase.isBusy && !panelIsKey && !panel.hasPendingConfirmation {
            panel.hide()
        }
    }

    // MARK: User activity

    private func wireActivityMonitor() {
        activity = UserActivityMonitor()
        activity.onUserTakeover = { [weak self] in
            guard let self else { return }
            // Whatever the setting says: two hands in one form could undo what the user does.
            self.skillGate.userTookOver()
            guard self.settings.pauseOnUserInput else { return }
            self.agent.userTookOver()
        }
        activity.onUserIdle = { [weak self] in
            guard let self, self.agent.phase == .paused else { return }
            self.agent.userResumed()
        }
        activity.onEscape = { [weak self] in
            guard let self else { return }
            // When Step 7 (Trial) is open: if the wizard window has focus, OnboardingWindow handles Esc in one place;
            // if another app has focus while holding the global shortcut, stop the trial microphone here.
            if let onboarding = self.onboarding, onboarding.isTrialOpen {
                if onboarding.isWindowKey { return }
                if onboarding.cancelTrialVoiceIfActive() { return }
            }
            // The card for Apple Speech or Standby closes unanswered: nothing is saved, nothing else ends.
            if self.panel.hasPendingAppleSpeechConsent {
                if !self.panelIsKey { self.panel.cancelAppleSpeechConsent() }
                return
            }
            if self.panel.hasPendingStandbyConsent {
                if !self.panelIsKey { self.panel.cancelStandbyConsent(cancelDownload: true) }
                return
            }
            // The handover card stops immediately on Escape and ends any active recording too.
            if self.panel.hasPendingHandover {
                self.cancelVoice()
                if !self.panelIsKey { self.panel.cancelHandover() }
                return
            }
            if self.localCommands.isBusy && self.panel.hasPendingConfirmation {
                self.localCommands.cancel()
                return
            }
            if let clip = self.astraClip, clip.status != .idle {
                self.cancelAstraClip(reset: false)
                return
            }
            // The focused bar handles its own Esc, including dismissing a confirmation.
            guard self.ptt.isSessionActive || (!self.panelIsKey && !self.panel.hasPendingConfirmation &&
                  (self.manualVoiceStarting || self.speech.isListening)) else { return }
            self.cancelVoice()
        }
        activity.onDoubleEscape = { [weak self] in
            guard let self else { return }
            if let onboarding = self.onboarding,
               Self.shouldIgnoreGlobalDoubleEscape(isTrialOpen: onboarding.isTrialOpen, isWindowKey: onboarding.isWindowKey) {
                return
            }
            // A local command running without a task is stopped too.
            guard self.agent.phase.isBusy || self.localCommands.isBusy || self.skillLauncher.hasStoppableWork else { return }
            self.stopTask()
        }
        activity.start()
    }

    /// When Step 7 has keyboard focus, the wizard owns Esc (first stops trial mic, second closes the wizard),
    /// so a double Esc must not also abort an unrelated running agent task.
    static func shouldIgnoreGlobalDoubleEscape(isTrialOpen: Bool, isWindowKey: Bool) -> Bool {
        isTrialOpen && isWindowKey
    }

    // MARK: Hotkey & settings

    private func setUpShortcuts() {
        shortcuts = ShortcutCenter(settings: settings, registrar: CarbonHotKeyRegistrar())
        shortcuts.setHandlers(for: .glide,
                              press: { [weak self] in self?.trialGate.hotKeyPressed() },
                              release: { [weak self] in self?.trialGate.hotKeyReleased() })
        shortcuts.setHandlers(for: .conversation,
                              press: { [weak self] in self?.conversationShortcutPressed() },
                              release: {})
        shortcuts.setHandlers(for: .astraClip,
                              press: { [weak self] in self?.astraClipShortcutPressed() },
                              release: { [weak self] in self?.astraClipShortcutReleased() })
        // The clip shortcut is taken from other apps only while it can work: the user agreed and picked Astra.
        shortcuts.astraClipWanted = { [weak self] in self?.settings.holdsAstraClipShortcut ?? false }
        shortcuts.onRegistrationChanged = { [weak self] role in self?.shortcutRegistrationChanged(role) }
        reportShortcutFailures(shortcuts.refresh())
    }

    /// A press in progress on a released or replaced shortcut can't be released any more: end it.
    private func shortcutRegistrationChanged(_ role: ShortcutRole) {
        switch role {
        case .glide:
            trialGate.resetAll()
            handlePTTEffects(ptt.resetAll())
            statusItem?.updateHotKeyName(settings.hotKey.displayName)
        case .conversation:
            break // A press acts at once: nothing is held.
        case .astraClip:
            cancelAstraClip(reset: true)
        }
    }

    private func reportShortcutFailures(_ failed: [ShortcutRole]) {
        for role in failed {
            let message = shortcuts.problems[role] ?? L10n.format("app.shortcut.register_failed", role.displayName)
            log.error("Could not register the \(role.rawValue, privacy: .public) shortcut: \(message, privacy: .public)")
            panel.agentError(message)
        }
    }

    private func observeSettings() {
        settings.$keepAnnotations.dropFirst().removeDuplicates().sink { [weak self] keep in
            guard let self else { return }
            self.overlay.setExpiry(enabled: !keep && !self.agent.phase.isBusy)
        }.store(in: &cancellables)
        settings.$dismissOnMouseMove.removeDuplicates().sink { [weak self] enabled in
            self?.overlay.dismissOnMouseMove = enabled
        }.store(in: &cancellables)
        settings.$screenshotPolicy.removeDuplicates().sink { [weak self] policy in
            guard let self else { return }
            self.perception.updateCapture(phase: self.agent.phase, policy: policy)
        }.store(in: &cancellables)

        // Anything that changes how the Claude process is launched restarts it (between tasks).
        // API models read their configuration (base URL, screenshots) at the start of every turn; a provider
        // or model switch restarts the session so the next task uses the new backend.
        Publishers.MergeMany(
            settings.$model.map { _ in () }.eraseToAnyPublisher(),
            settings.$aiActivationState.map { _ in () }.eraseToAnyPublisher(),
            settings.$effort.map { _ in () }.eraseToAnyPublisher(),
            settings.$customInstructions.map { _ in () }.eraseToAnyPublisher(),
            settings.$claudePath.map { _ in () }.eraseToAnyPublisher(),
            settings.$providerBaseURLs.map { _ in () }.eraseToAnyPublisher(),
            settings.$providerImageModes.map { _ in () }.eraseToAnyPublisher()
        )
        .dropFirst(7)
        .debounce(for: .milliseconds(600), scheduler: RunLoop.main)
        .sink { [weak self] in
            guard let self else { return }
            self.connectionMayHaveChanged() // Also another address or key for the same model, or another service.
            self.panel.setModel(self.settings.barModelID)
            self.agent.settingsChanged()
            if !self.settings.isAIActivated && !self.agent.phase.isBusy {
                self.session.shutdown()
            }
            Task { await self.refreshClaudeStatus() }
        }
        .store(in: &cancellables)

        settings.$aiActivationState
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                self.panel.setModel(self.settings.barModelID)
                if state != .activated && !self.agent.phase.isBusy {
                    self.session.shutdown()
                }
                Task { await self.refreshClaudeStatus() }
            }
            .store(in: &cancellables)

        // Close the waiting Claude CLI interpretation standby right away on model, path, activation, override, or switch changes.
        Publishers.MergeMany(
            settings.$model.map { _ in () }.eraseToAnyPublisher(),
            settings.$aiActivationState.map { _ in () }.eraseToAnyPublisher(),
            settings.$claudePath.map { _ in () }.eraseToAnyPublisher(),
            settings.$modelInterpretsCommands.map { _ in () }.eraseToAnyPublisher(),
            settings.$activeAgentModelOverride.map { _ in () }.eraseToAnyPublisher()
        )
        .dropFirst(5)
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            self?.claudeShelfInterpreter?.syncConfiguration()
        }
        .store(in: &cancellables)

        // Track provider base URL, Claude path, and key changes immediately to invalidate handover consents/auto baselines.
        settings.$providerBaseURLs
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] updated in
                guard let self else { return }
                let allKeys = Set(self.lastKnownBaseURLs.keys).union(updated.keys)
                for id in allKeys where self.lastKnownBaseURLs[id] != updated[id] {
                    self.settings.demoteHandoverAutoToAskIfMatches(providerID: id, addressChanged: true)
                    self.agent.notifySuccessorConnectionChanged(providerID: id)
                }
                self.lastKnownBaseURLs = updated
                self.agent.noteAutomaticSuccessorIdentities()
            }
            .store(in: &cancellables)

        settings.$claudePath
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] updated in
                guard let self, updated != self.lastKnownClaudePath else { return }
                self.lastKnownClaudePath = updated
                self.settings.demoteHandoverAutoToAskIfMatches(providerID: AppSettings.claudeProviderID, addressChanged: false)
                self.agent.notifySuccessorConnectionChanged(providerID: AppSettings.claudeProviderID)
                self.agent.noteAutomaticSuccessorIdentities()
            }
            .store(in: &cancellables)

        settings.$hiddenProviders
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hidden in
                guard let self else { return }
                for id in hidden {
                    self.agent.clearPlanLimit(forProviderID: id)
                }
                self.agent.noteAutomaticSuccessorIdentities()
            }
            .store(in: &cancellables)

        // A saved or removed API key changes the setup hint (each request reads the key itself).
        apiKeys.$revision
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                DispatchQueue.main.async {
                    for preset in ModelPreset.all {
                        let rev = self.apiKeys.credentialRevision(for: preset.id)
                        if self.lastKnownKeyRevisions[preset.id] != rev {
                            self.lastKnownKeyRevisions[preset.id] = rev
                            self.settings.demoteHandoverAutoToAskIfMatches(providerID: preset.id, addressChanged: false)
                            self.agent.notifySuccessorConnectionChanged(providerID: preset.id)
                        }
                    }
                    self.agent.noteAutomaticSuccessorIdentities()
                    self.connectionMayHaveChanged()
                    Task { await self.refreshClaudeStatus() }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: CodexAccountTracker.didChange, object: CodexAccountTracker.shared)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.codexAccountChanged() } }
            .store(in: &cancellables)

        // Shortcuts normally change through ShortcutCenter (Settings), which registers them itself; this
        // catches every other change, and holds or releases the clip shortcut as consent, model, Screenshots
        // and Codex's Image input change (a clip being recorded or analyzed is cancelled at once).
        settings.shortcutAndClipSettingsChanges
            .sink { [weak self] in
                guard let self else { return }
                let clipsAllowed = self.settings.astraClipBlocker == nil
                if !clipsAllowed { self.cancelAstraClip(reset: true) }
                self.astraClip?.isEnabled = clipsAllowed
                self.reportShortcutFailures(self.shortcuts.refresh())
                self.statusItem?.updateHotKeyName(self.settings.hotKey.displayName)
            }
        .store(in: &cancellables)

        voiceStandbyBridge.observeVoiceSettings(settings) { [weak self] kind, _ in
            guard let self else { return }
            self.cancelVoiceForModelChange()
            VoiceModelStore.shared.select(kind)
            DispatchQueue.main.async {
                guard self.settings.voiceModelLanguage != nil else { return }
                VoiceModelStore.shared.prepare()
            }
        }

        settings.$pushToTalk
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] enabled in
                DispatchQueue.main.async {
                    guard let self, !enabled, self.ptt.isSessionActive else { return }
                    self.handlePTTEffects(self.ptt.cancel())
                }
            }
            .store(in: &cancellables)

        settings.$interfaceLanguage
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await self.refreshClaudeStatus() }
            }
            .store(in: &cancellables)
    }

    // MARK: Debug

    /// `Glide --panel-snapshot <prefix>`: renders the command bar in every state, in light and dark
    /// appearance, to <prefix>-<state>-<light|dark>.png, then Settings and onboarding with API providers
    /// selected, to <prefix>-<state>.png, and quits. Settings and onboarding use a throwaway defaults domain
    /// (the user's settings are never changed) and no Keychain access. Nothing here reads the screen or
    /// calls the agent or speech: the panel is driven through its AgentUI methods, and the confirmation
    /// is always declined.
    private func runSnapshots(base: String) async {
        func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        func save(_ name: String, _ render: (URL) -> String) {
            print(name + ": " + render(URL(fileURLWithPath: base + "-" + name + ".png")))
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        let settle = 0.7
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            func shot(_ state: String) { save("\(state)-\(appearanceName)") { panel.debugSnapshot(to: $0) } }

            panel.debugReset()
            panel.setModel(settings.model)
            panel.show()
            panel.resignKeyFocus()
            await pause(settle)
            shot("resting")

            panel.focusInput()
            await pause(settle)
            shot("typing-empty")

            panel.debugSetInput("open my calendar and find a free hour")
            await pause(settle)
            shot("typing-draft")
            // A draft keeps the typing layout after focus leaves.
            panel.resignKeyFocus()
            await pause(settle)
            shot("typing-draft-unfocused")
            panel.focusInput()

            panel.debugSetInput("")
            panel.setSetupHint("Claude Code isn't signed in. Run `claude` in Terminal once and sign in there.")
            await pause(settle)
            shot("typing-hint")
            panel.setSetupHint(nil)

            panel.setListening(true)
            for index in 0..<20 { panel.setVoiceLevel(Float(0.2 + 0.6 * Double(index) / 19)) }
            panel.setLiveTranscript("open my calendar and")
            await pause(settle)
            shot("listening")
            panel.setListening(false)
            panel.setLiveTranscript(nil)

            panel.resignKeyFocus()
            panel.voiceCommitted("open my calendar and add lunch with Sam on Friday")
            await pause(settle)
            shot("transcribing")

            panel.agentTaskStarted("open Messages and tell Alex I'll be there at 6")
            panel.agentPhaseChanged(.acting)
            panel.agentActivity("Click #12 “Send”")
            await pause(settle)
            shot("working")

            panel.agentActivity(nil)
            panel.agentPhaseChanged(.thinking)
            await pause(settle)
            shot("working-thinking")

            panel.agentPhaseChanged(.acting)
            panel.agentActivity("Type #8 “See you at 6”")
            panel.focusInput()
            await pause(settle)
            shot("steering")
            panel.resignKeyFocus()

            panel.agentSaid("I found your conversation with Alex in Messages and I'm typing your reply now. I'll ask before sending it.")
            await pause(settle)
            shot("working-reply")

            panel.agentPhaseChanged(.paused)
            await pause(settle)
            shot("paused")

            panel.agentPhaseChanged(.confirming)
            let confirmation = Task { await self.panel.agentConfirm("Send “See you at 6” to Alex in Messages?") }
            await pause(settle)
            shot("confirm")
            panel.focusInput()
            await pause(settle)
            shot("confirm-key")
            panel.debugDeclineConfirmation()
            print("confirm answered: \(await confirmation.value)")
            panel.resignKeyFocus()

            // The state from a failed OpenCode task: the instruction, then an error that must be readable.
            panel.agentTaskStarted("open Safari and search for the weather")
            panel.setModel("opencode/deepseek-v4.1-flash-free")
            panel.agentError("OpenCode's free usage limit is reached for now. Try again later, pick another provider in Hyperglide Settings, or subscribe to OpenCode Go.")
            panel.agentPhaseChanged(.error("limit"))
            await pause(settle)
            shot("error")
            // Focused: the field takes the top row and the red glyph stays in the glyph column.
            panel.focusInput()
            await pause(settle)
            shot("error-key")
            panel.resignKeyFocus()

            panel.debugReset()
            panel.agentError("The shortcut ⌃⌥Space is used by another app. Pick another one in Settings.")
            await pause(settle)
            shot("error-idle")

            panel.debugReset()
            panel.agentTaskStarted("what's the weather in Lisbon this weekend?")
            panel.agentPhaseChanged(.thinking)
            panel.agentSaid("Sunny on Saturday, around 24°C. Sunday turns cloudy in the afternoon, with a chance of light rain in the evening.")
            panel.agentMetrics(TurnMetrics(firstTokenMs: 640, firstActionMs: 1240, turnMs: 3100))
            panel.agentPhaseChanged(.idle)
            await pause(settle)
            shot("finished")

            panel.agentTaskStarted("clean up my desktop")
            panel.agentPhaseChanged(.acting)
            panel.noteStopRequested()
            panel.agentPhaseChanged(.idle)
            await pause(settle)
            shot("stopped")

            // A long conversation: grows to its limit, then scrolls with the newest message visible.
            panel.agentTaskStarted("find the cheapest flight to Lisbon next Friday and show me the options")
            panel.agentPhaseChanged(.thinking)
            panel.agentSaid("Opening Google Flights and searching for flights to Lisbon on Friday.")
            panel.agentSaid("The cheapest is TAP at €142, leaving 07:05 with one stop in Porto.")
            panel.voiceCommitted("only direct flights please")
            panel.agentSaid("Filtering to nonstop flights now.")
            panel.agentSaid("Nonstop options: easyJet €168 at 09:40, TAP €189 at 13:15 and Ryanair €174 at 18:50.")
            panel.agentSaid("The easyJet flight is the cheapest nonstop. Its fare includes one small bag only.")
            panel.agentSaid("I left the results open in Safari, sorted by price.")
            panel.agentPhaseChanged(.idle)
            panel.focusInput()
            await pause(settle)
            shot("conversation")

            panel.debugReset()
            panel.resignKeyFocus()
            panel.agentTaskStarted("open Messages and tell Alex I'll be there at 6")
            panel.agentPhaseChanged(.acting)
            panel.agentActivity("Click #12 “Send”")
            await pause(0.3)
            panel.debugSetHovered(true)
            await pause(settle)
            shot("hover")
            panel.debugSetHovered(false)

            panel.debugReset()
            panel.resignKeyFocus()
            await pause(settle)
            panel.debugSetAnchor(.leading)
            await pause(settle)
            shot("anchored-leading")
            panel.debugSetAnchor(.trailing)
            await pause(settle)
            shot("anchored-trailing")
            panel.debugReset()
            panel.hide()
            await pause(0.3)

            // A note and a circle as the overlay draws them, rendered offscreen (nothing goes on screen).
            let note = ResolvedAnnotation(kind: .note, rect: CGRect(x: 420, y: 300, width: 120, height: 36), points: [],
                                          label: "This is the Send button. Click it when you're ready, or ask me to send it for you.",
                                          color: nil)
            let circle = ResolvedAnnotation(kind: .circle, rect: CGRect(x: 420, y: 300, width: 120, height: 36), points: [],
                                            label: nil, color: nil)
            save("overlay-note-\(appearanceName)") { url in
                OverlayDrawing.debugRender([note, circle], over: appearanceName == "dark" ? .darkGray : .lightGray, to: url)
            }
        }
        NSApp.appearance = nil

        let suite = "app.hyperglide.snapshot"
        guard let defaults = UserDefaults(suiteName: suite) else { exit(1) }
        defaults.removePersistentDomain(forName: suite)
        let scratch = AppSettings(defaults: defaults)
        let status: (String) async -> ClaudeStatus = { path in await ClaudeCLI.status(override: path, exactPath: true) }
        let cases: [(name: String, model: String, onboarding: Bool)] = [
            ("settings", "openrouter/deepseek/deepseek-v4.1-flash", false),
            ("settings-custom", "custom-openai/", false),
            ("settings-local", "lmstudio/", false),
            ("settings-claude", "haiku", false),
            ("settings-opencode", "opencode/deepseek-v4.1-flash-free", false),
            ("onboarding", "kimi/kimi-k2.7-code-highspeed", true),
        ]
        for item in cases {
            scratch.model = item.model
            // The command bar's menu for this state (providers with a key in the environment are listed).
            let menu = scratch.modelMenuSections(keys: apiKeys)
                .map { "\($0.title) [\($0.choices.map(\.menuTitle).joined(separator: ", "))]" }
            print("\(item.name) menu: " + menu.joined(separator: " | ") + "; pill: \(ModelChoice.named(scratch.model).name)")
            if item.onboarding {
                let window = OnboardingWindowController(settings: scratch, claudeCheck: status,
                                                        permissions: permissions, hotKeyName: scratch.hotKey.displayName)
                window.show()
                await pause(1.2)
                save(item.name) { window.debugSnapshot(to: $0) }
            } else {
                let window = SettingsWindowController(settings: scratch, claudeCheck: status, permissions: permissions,
                                                      autosavesFrame: false)
                window.show()
                await pause(1.2)
                save(item.name) { window.debugSnapshot(to: $0) }
                window.close()
            }
        }
        defaults.removePersistentDomain(forName: suite)
        exit(0)
    }

    /// `Glide --dump-screen`: print what the model would see for the frontmost app, then quit.
    private func dumpScreenAndExit() {
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            let text = await perception.debugDump()
            FileHandle.standardOutput.write(Data((text + "\n").utf8))
            exit(0)
        }
    }

    // MARK: Microphone leases

    private func claimPTTLease() {
        voiceStandbyBridge?.claimPTTLease(deviceUID: settings.voiceInputDeviceUID)
    }

    private func releasePTTLease() {
        voiceStandbyBridge?.releasePTTLease()
    }

    private func claimConversationLease() {
        voiceStandbyBridge?.claimConversationLease(deviceUID: settings.voiceInputDeviceUID)
    }

    private func releaseConversationLease() {
        voiceStandbyBridge?.releaseConversationLease()
    }

    private func releaseAstraClipLease() {
        voiceStandbyBridge?.releaseAstraClipLease()
    }

    private func claimTrialVoiceLease() {
        voiceStandbyBridge?.claimTrialVoiceLease(deviceUID: settings.voiceInputDeviceUID)
    }

    private func releaseTrialVoiceLease() {
        voiceStandbyBridge?.releaseTrialVoiceLease()
    }

    private func releaseAllMicrophoneLeases() {
        voiceStandbyBridge?.releaseAllLeases()
    }
}

// MARK: - PanelDelegate

extension AppDelegate: PanelDelegate {
    func panelSubmitted(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        submitToAgent(trimmed, source: .typed, target: commandTargets.target(), begun: nil)
    }

    func panelRequestedStop() {
        stopTask()
    }

    func panelToggledVoice() {
        toggleVoice()
    }

    func panelCancelledVoice() {
        cancelVoice()
    }

    func panelRequestedNewConversation() {
        newConversation()
    }

    func panelRequestedSettings() {
        if !settings.isAIActivated {
            settingsWindow.selectSection(.ai)
        }
        settingsWindow.show()
    }

    func panelRequestedAISetup() {
        openAISetup(target: .catalog)
    }

    func panelRequestedAISetup(target: SettingsAITarget) {
        openAISetup(target: target)
    }

    /// A model picked in either bar goes through the one activation rule: the previous model stays until the check
    /// confirms the new one. During a task, a pause or a clip it is only refused.
    func panelSelectedModel(_ modelID: String) {
        if let busy = settings.activationBusyProblem() {
            panel.showLocalFeedback(busy, error: true)
            panel.setModel(settings.barModelID)
            return
        }
        guard modelID != AppSettings.unselectedModelID else {
            openAISetup()
            return
        }
        settings.requestModelSelection(modelID, keys: apiKeys) { [weak self] problem in
            guard let self else { return }
            self.panel.setModel(self.settings.barModelID)
            guard let problem else { return } // Activated: `modelActivated` clears what stood against it.
            if self.settings.activationBusyProblem() != nil {
                self.panel.showLocalFeedback(problem, error: true) // A task, a pause or a clip: nothing to set up.
            } else {
                self.modelChoiceFailed(problem, target: LocalCommandRouter.setupTarget(for: modelID))
            }
        }
    }

    /// A model picked in a bar or by a command that isn't ready: listening stops (words heard so far go into an empty
    /// field, a newer draft stays), and the reason stays in the bar with the step for that service.
    private func modelChoiceFailed(_ problem: String, target: SettingsAITarget) {
        let heard = panel.model.liveTranscript ?? panel.model.settlingTranscript
        cancelVoiceForBlockedAI()
        if let heard { panel.preserveDraftIfEmpty(heard) }
        showRepair(for: ModelStartGate.choiceRefusal(problem, target: target, settings: settings, keys: apiKeys))
    }
}

// MARK: - AgentUI fan-out

/// Forwards the agent's UI calls to the panel, speaks replies when enabled, and lets the
/// app react to new tasks.
@MainActor
final class AgentUIFanout: AgentUI {
    private let panel: CommandPanelController
    private let speaker: ReplySpeaker
    private let isVoiceCaptureActive: @MainActor () -> Bool
    var onTaskStarted: (() -> Void)?
    var remoteApp: () -> String? = { nil }
    var onNeedsAISetup: ((String) -> Void)?
    var onMissingPermission: ((PermissionRequirement, String?) -> Void)?
    /// What the agent drew or is saying belongs to a conversation that ended with its connection.
    var onConnectionChanged: (() -> Void)?

    init(panel: CommandPanelController, speaker: ReplySpeaker, isVoiceCaptureActive: @escaping @MainActor () -> Bool) {
        self.panel = panel
        self.speaker = speaker
        self.isVoiceCaptureActive = isVoiceCaptureActive
    }

    func agentPhaseChanged(_ phase: AgentPhase) { panel.agentPhaseChanged(phase) }
    func agentActivity(_ text: String?) { panel.agentActivity(text) }

    /// Only shown: the complete reply is read aloud once, from `agentSaid`.
    func agentSaying(_ text: String?) { panel.agentSaying(text) }

    func agentSaid(_ text: String) {
        panel.agentSaid(text)
        // Don't talk over the microphone: the recognizer would transcribe our own voice.
        if panel.model.remoteTask == nil, !isVoiceCaptureActive() { speaker.speak(text) }
    }

    func agentError(_ text: String) { panel.agentError(text) }

    func agentConfirm(_ question: String) async -> Bool { await panel.agentConfirm(question) }
    func agentConfirm(_ question: String, answer: ConsentAnswer) async -> Bool { await panel.agentConfirm(question, answer: answer) }
    func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
        await panel.agentConfirm(question, answer: answer, prompt: prompt, source: .app)
    }
    func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool {
        await panel.agentConfirm(question, answer: answer, prompt: prompt, source: source)
    }
    func agentMetrics(_ metrics: TurnMetrics) { panel.agentMetrics(metrics) }

    func agentTaskStarted(_ instruction: String) {
        speaker.stop()
        onTaskStarted?()
        panel.model.dismissFinishedRemoteTask()
        if let app = remoteApp() {
            panel.model.remoteTask = .init(app: app, state: .running)
            panel.agentTaskStarted(L10n.format("task.bar.instruction", instruction))
        } else {
            panel.agentTaskStarted(instruction)
        }
    }

    func agentNeedsAISetup(for instruction: String) {
        onNeedsAISetup?(instruction)
    }

    func agentMissingPermission(_ requirement: PermissionRequirement, instruction: String?) {
        speaker.stop()
        onMissingPermission?(requirement, instruction)
    }

    /// Asks `mayRetry` before the error card's Try Again takes the instruction from the conversation on show: that may
    /// have been said on another connection. When it may not, the agent has the conversation cleared instead. While a
    /// picked model is checked nothing is asked and nothing is sent: the card and the field stay as they are.
    func guardRetry(_ mayRetry: @escaping @MainActor () -> Bool) {
        let retry = panel.model.onRetry
        // The model keeps this closure: the panel only weakly.
        panel.model.onRetry = { [weak panel] in
            guard let panel, !panel.isCheckingModel, mayRetry() else { return }
            retry()
        }
    }

    func agentConnectionChanged(unsent: String?) {
        speaker.stop()
        // The conversation goes, with words put back for the earlier connection that nobody edited; the user's draft,
        // words kept for setup and the notes stay. What was never sent stays, so the card can offer exactly that again.
        panel.connectionChanged(unsent: unsent)
        onConnectionChanged?()
    }

    func agentInstructionNotSent(_ instruction: String) {
        // Back into an empty field for the user to send on their own; a newer draft wins.
        panel.instructionNotSent(instruction)
    }

    func agentAskHandover(_ offer: HandoverOffer) async -> HandoverChoice {
        await panel.agentAskHandover(offer)
    }

    func agentHandoverReadinessChanged(_ state: HandoverReadinessState) {
        panel.agentHandoverReadinessChanged(state)
    }

    func agentHandoverStatus(_ notice: HandoverNotice) {
        panel.agentHandoverStatus(notice)
    }

    func agentHandoverSubstitutionChanged(_ substitution: HandoverSubstitution?) {
        panel.agentHandoverSubstitutionChanged(substitution)
    }

    func agentDismissConfirmation() {
        panel.agentDismissConfirmation()
    }
}

// MARK: - Stop & Apple Speech (R6)

/// Stop, cancellation and Apple Speech consent (R6) where the app's parts meet. The app delegate builds it once;
/// tests build it with the real settings, bar and router on isolated defaults and stand-ins for the agent and the microphone.
@MainActor
final class SpeechAndStopCoordinator {
    private let settings: AppSettings
    private let panel: CommandPanelController
    private let localCommands: LocalCommandRouter
    private let agentIsBusy: @MainActor () -> Bool
    private let stopAgent: @MainActor () -> Void
    /// Ends listening, a hold's pre-roll, a start under way and transcripts not yet delivered, sending nothing.
    private let dropVoice: @MainActor () -> Void
    /// The answer for Apple Speech as last heard (R6). `$appleSpeechConsent` publishes before the setting changes.
    private var appleSpeechConsent: AppleSpeechConsent
    private var subscriptions = Set<AnyCancellable>()

    init(settings: AppSettings, panel: CommandPanelController, localCommands: LocalCommandRouter,
         agentIsBusy: @escaping @MainActor () -> Bool,
         stopAgent: @escaping @MainActor () -> Void,
         dropVoice: @escaping @MainActor () -> Void) {
        self.settings = settings
        self.panel = panel
        self.localCommands = localCommands
        self.agentIsBusy = agentIsBusy
        self.stopAgent = stopAgent
        self.dropVoice = dropVoice
        appleSpeechConsent = settings.appleSpeechConsent
        // Synchronously, on the main actor where `setAppleSpeechConsent` publishes: nothing heard for Apple outlives the
        // change by a turn of the run loop.
        settings.$appleSpeechConsent
            .dropFirst()
            .sink { [weak self] consent in MainActor.assumeIsolated { self?.appleSpeechConsentChanged(to: consent) } }
            .store(in: &subscriptions)
    }

    /// Stop from the bar, the menu or Esc twice. The agent's task and a local command end together, with their questions,
    /// and a pending Apple Speech card is withdrawn unanswered.
    func stop() {
        let agentBusy = agentIsBusy()
        let handoverOpen = panel.hasPendingHandover
        panel.cancelAppleSpeechConsent() // Unanswered: nothing saved, it asks again at the next attempt (R6).
        panel.cancelSkillStartConsent()
        localCommands.cancel()
        // No task ran (only a local command, a card, or nothing): there is none to mark as stopped.
        guard agentBusy || handoverOpen else { return }
        if handoverOpen { dropVoice() }
        panel.noteStopRequested()
        panel.cancelHandover()
        if agentBusy { stopAgent() }
    }

    /// What Stop Task in the menu can end besides the agent's task: a local command (or its question), the card for
    /// Apple Speech, a skill start consent card, or a handover card waiting in the bar.
    var hasOtherStoppableWork: Bool {
        localCommands.isBusy || panel.hasPendingAppleSpeechConsent || panel.hasPendingSkillStartConsent || panel.hasPendingHandover
    }

    // MARK: Apple Speech as the voice's recipient (R6)

    /// The yes for Apple Speech was taken back, from anywhere: the microphone's state of this moment ends immediately
    /// (`dropVoice`): listening, a hold (also one still under its threshold) with its pre-roll, a start under way,
    /// words on show and transcripts not yet delivered. The listener ends its own session and the bar withdraws its card.
    /// The agent, earlier instructions, clips, recordings and other consents stay; a yes given again starts nothing.
    private func appleSpeechConsentChanged(to consent: AppleSpeechConsent) {
        let previous = appleSpeechConsent
        appleSpeechConsent = consent
        guard previous == .granted, consent != .granted else { return }
        dropVoice()
        // Here as well, not only in `dropVoice`: the listener may already have stopped (its subscription can run first),
        // so what `dropVoice` reads as active may say nothing is. The bar's microphone, live words and words being
        // finished go regardless; the draft, a clip's row and a task stay, and the keyboard is not taken.
        panel.setListening(false)
        panel.setLiveTranscript(nil)
        panel.clearVoiceTranscribing()
    }

    /// A voice start (a held shortcut or a conversation) the listener refused before it opened anything, because of the
    /// voice's recipient or a missing on-Mac model. The microphone stays off and nothing is tried again by itself.
    /// Without an answer, the bar's card asks (a card already asking stays as it is). After a no, or without a model the
    /// hold may use, the reason (pointing to Settings → Głos) and the field take over, the draft kept; nothing asks again
    /// and no settings open by themselves.
    /// - Returns: false for any other error, which the caller shows as before.
    @discardableResult
    func voiceStartRefused(_ error: Error) -> Bool {
        guard let refusal = error as? SpeechListenerError else { return false }
        switch refusal {
        case .appleSpeechConsentRequired, .appleSpeechDenied:
            switch settings.appleSpeechConsent {
            case .undecided: panel.requestAppleSpeechConsent()
            case .denied: returnToTyping(SpeechListenerError.appleSpeechDenied.localizedDescription)
            case .granted: break // Allowed meanwhile: the next attempt is the user's own.
            }
            return true
        case .localModelNotReady:
            returnToTyping(refusal.localizedDescription)
            return true
        default:
            return false
        }
    }

    /// The reason as an error line (unlike a result, it leaves a clip's row alone), then the field with its draft.
    private func returnToTyping(_ reason: String) {
        panel.agentError(reason)
        panel.focusInput()
    }

    /// "Użyj tylko modelu na Macu" on the Apple Speech card, `.denied` already saved: from now on a held shortcut uses the
    /// model on this Mac alone, never Apple (`localPushToTalk`, as the user's own choice), and holding is on. Without a
    /// model that covers the speech language and is ready now (not one only on disk, still loading or failed), Settings
    /// opens on Głos to fix the choice: no other model is picked, nothing is downloaded, nothing listens and no AI is
    /// activated.
    func useLocalSpeech(modelReady: (VoiceAccuracy) -> Bool, openVoiceSettings: () -> Void) {
        if !settings.localPushToTalk || !settings.localPushToTalkWasChosen { settings.localPushToTalk = true }
        if !settings.pushToTalk { settings.pushToTalk = true }
        let ready = settings.voiceModelLanguage != nil && modelReady(settings.voiceAccuracy)
        if !ready { openVoiceSettings() }
    }

    /// `kind` is the model `store` has loaded and ready now. On disk only, loading, downloading, failed or another
    /// selection is not ready. Reads only: nothing loads or downloads.
    static func localModelReady(_ kind: VoiceAccuracy, in store: VoiceModelStore) -> Bool {
        store.selection == kind && store.isReady && store.state == .ready
    }

    /// The microphone's part of `dropVoice`, in this order: a hold of the shortcut first (`cancelHold`, its effects
    /// handled: a hold under its threshold erases its pre-roll, one listening ends without sending), then, read again
    /// on its own, a conversation or its start. A hold pressed during a conversation must not leave it listening.
    static func dropCapture(cancelHold: () -> [PushToTalkEffect],
                            handle: ([PushToTalkEffect]) -> Void,
                            conversationActive: () -> Bool,
                            stopConversation: () -> Void) {
        let effects = cancelHold()
        if !effects.isEmpty { handle(effects) }
        if conversationActive() { stopConversation() }
    }
}
