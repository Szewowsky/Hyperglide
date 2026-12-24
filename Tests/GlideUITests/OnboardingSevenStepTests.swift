import AppKit
import SwiftUI
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// The seven-step setup, from the first launch to the last page.
@MainActor
final class OnboardingSevenStepTests: XCTestCase {
    private final class StubPermissions: PermissionsProviding {
        var states: [PermissionKind: PermissionState] = [
            .screenRecording: .denied,
            .accessibility: .denied,
            .microphone: .notDetermined,
            .speechRecognition: .notDetermined,
        ]
        var requested: [PermissionKind] = []
        var openedSettings: [PermissionKind] = []

        func state(_ kind: PermissionKind) -> PermissionState { states[kind] ?? .notDetermined }
        func request(_ kind: PermissionKind) async -> PermissionState {
            requested.append(kind)
            return state(kind)
        }
        func openSystemSettings(_ kind: PermissionKind) {
            openedSettings.append(kind)
        }
    }

    private final class StubKeyStorage: APIKeyStorage {
        private var entries: [String: (value: String, binding: KeyBinding)] = [:]
        func value(_ account: String) -> String? { entries[account]?.value }
        func readValue(account: String) -> KeychainStore.ReadResult {
            guard let entry = entries[account] else { return .notFound }
            return .found(entry.value, .bound(entry.binding))
        }
        func lookUp(account: String) -> KeychainStore.Presence {
            guard let entry = entries[account] else { return .absent }
            return .present(.bound(entry.binding))
        }
        func save(_ value: String, binding: KeyBinding, account: String) -> Bool {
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

    private var suites: [String] = []

    override func setUp() async throws {
        AccessibleTexts.enable(true)
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        for suite in suites {
            InMemoryDefaults().removePersistentDomain(forName: suite)
        }
        suites = []
        AppearanceStore.shared.follow(AppSettings(defaults: nil))
        AppearanceStore.shared.set(AppearanceStyle())
        L10n.setSelection(.system)
    }

    private func makeDefaults(_ label: String = "seven-step") -> (name: String, defaults: UserDefaults) {
        let name = "app.hyperglide.tests.\(label).\(UUID().uuidString)"
        suites.append(name)
        let defaults = InMemoryDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (name, defaults)
    }

    private func makeSettings(_ defaults: UserDefaults? = nil, language: InterfaceLanguage = .polish) -> AppSettings {
        let resolved = defaults ?? makeDefaults().defaults
        let settings = AppSettings(defaults: resolved, preferredLanguages: ["en-US"])
        settings.interfaceLanguage = language
        settings.cliInstallCheck = { _ in false }
        AppearanceStore.shared.follow(settings)
        return settings
    }

    private func makeKeys(_ settings: AppSettings, storage: StubKeyStorage = StubKeyStorage()) -> (APIKeyStore, StubKeyStorage) {
        let keys = APIKeyStore(
            storage: storage,
            allowsEnvironment: false,
            environment: { [:] },
            address: { [weak settings] in settings?.keyAddress(for: $0) }
        )
        return (keys, storage)
    }

    private func makeController(
        _ settings: AppSettings,
        initialPage: OnboardingPage? = nil,
        permissions: StubPermissions? = nil,
        claude: ClaudeStatus = ClaudeStatus(),
        keys: APIKeyStore? = nil,
        codexStatus: @escaping () -> CodexAccountStatus? = { nil },
        saveStatus: SettingsSaveStatus? = nil,
        yieldToPreviousApp: @escaping @MainActor () -> Void = {}
    ) -> OnboardingWindowController {
        let resolvedKeys = keys ?? makeKeys(settings).0
        let controller = OnboardingWindowController(
            settings: settings,
            initialPage: initialPage,
            claudeStatus: { claude },
            permissions: permissions ?? StubPermissions(),
            hotKeyName: "⌃⌥Space",
            keys: resolvedKeys,
            codexStatusProvider: codexStatus,
            codexAccount: { CodexAccountMark(revision: 0, signedIn: codexStatus() == .chatGPT) },
            makeProviderState: {
                UIProviderSetupState(
                    testConnection: { _ in ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok") },
                    listProviderModels: { _, _ in ["llama3"] },
                    openCodeSignIn: { .absent }
                )
            },
            saveStatus: saveStatus,
            yieldToPreviousApp: yieldToPreviousApp
        )
        controller.windowForTesting.alphaValue = 0
        controller.windowForTesting.ignoresMouseEvents = true
        return controller
    }

    private func settle(_ window: NSWindow, milliseconds: Int = 120) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(milliseconds))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func texts(in window: NSWindow) async throws -> [String] {
        _ = AccessibleTexts.all(in: window)
        try await settle(window, milliseconds: 60)
        return AccessibleTexts.all(in: window)
    }

    private func press(_ label: String, in window: NSWindow, line: UInt = #line) async throws {
        _ = AccessibleTexts.all(in: window)
        var found: NSObject?, seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard found == nil, seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ name: String) -> Any? { object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil }
            let role = (read("accessibilityRole") as? NSAccessibility.Role)
                ?? (read("accessibilityRole") as? String).map(NSAccessibility.Role.init)
            if read("accessibilityLabel") as? String == label || read("accessibilityTitle") as? String == label,
               role != .staticText, role != .group {
                found = object
                return
            }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
            (object as? NSView)?.subviews.forEach(visit)
        }
        window.contentView.map(visit)
        _ = try XCTUnwrap(found, "no control named \(label)", line: line)
            .perform(NSSelectorFromString("accessibilityPerformPress"))
        try await settle(window, milliseconds: 80)
    }

    // MARK: - Seven steps, counter, dedicated views, PL & EN at 560 pt

    func testAllSevenStepsRenderWithCounterAndDedicatedViewsInPLAndEN() async throws {
        for (language, expectedSteps) in [
            (InterfaceLanguage.polish, [
                ("1 z 7", "Jaki klimat?", "Pomiń konfigurację"),
                ("2 z 7", "Jak mam być na ekranie?", "Pomiń konfigurację"),
                ("3 z 7", "Z jakim AI mam pracować?", "Pomiń na razie"),
                ("4 z 7", "Mogę widzieć ekran?", "Z tą zgodą"),
                ("5 z 7", "Mogę klikać i pisać za Ciebie?", "Z tą zgodą"),
                ("6 z 7", "Chcesz do mnie mówić?", "Model na Macu"),
                ("7 z 7", "Wpisz: Pokaż komendy", "Wyślij"),
            ]),
            (InterfaceLanguage.english, [
                ("1 of 7", "What's your vibe?", "Skip setup"),
                ("2 of 7", "How should I appear on screen?", "Skip setup"),
                ("3 of 7", "Which AI should I work with?", "Skip for now"),
                ("4 of 7", "May I see your screen?", "With it"),
                ("5 of 7", "May I click and type for you?", "With it"),
                ("6 of 7", "Want to talk to me?", "Model on this Mac"),
                ("7 of 7", "Type: Show commands", "Send"),
            ]),
        ] {
            let settings = makeSettings(language: language)
            let controller = makeController(settings)
            let window = controller.windowForTesting
            let pager = controller.pagerForTesting
            defer { window.close() }

            XCTAssertEqual(OnboardingPage.allCases.count, 7)
            for (index, page) in OnboardingPage.allCases.enumerated() {
                pager.go(to: page)
                try await settle(window, milliseconds: 90)
                XCTAssertEqual(window.frame.width, 560, accuracy: 1, "\(language) \(page)")
                let shown = try await texts(in: window)
                let (counter, heading, marker) = expectedSteps[index]
                XCTAssertTrue(shown.contains(counter), "\(language) \(page) missing counter \(counter): \(shown)")
                XCTAssertTrue(shown.contains(heading), "\(language) \(page) missing heading \(heading): \(shown)")
                XCTAssertTrue(shown.contains { $0.contains(marker) }, "\(language) \(page) missing marker \(marker): \(shown)")
            }
        }
    }

    func testStepsFourToSixGrantPermissionsAndAdvanceOnConfirmation() async throws {
        let settings = makeSettings(language: .polish)
        let permissions = StubPermissions()
        let controller = makeController(settings, permissions: permissions)
        let window = controller.windowForTesting
        let pager = controller.pagerForTesting
        defer { window.close() }

        var clock: TimeInterval = 100
        pager.now = { clock }

        // Step 4: Screen
        pager.go(to: .screen)
        clock += 0.5
        try await settle(window)
        try await press("Otwórz Ustawienia", in: window)
        XCTAssertEqual(permissions.openedSettings, [.screenRecording])
        XCTAssertTrue(controller.permissionCardForTesting.isOpen)
        permissions.states[.screenRecording] = .granted
        controller.refreshPermissionsForTesting()
        try await settle(window)
        var shown = try await texts(in: window)
        XCTAssertTrue(shown.contains("Dalej"), "\(shown)")
        XCTAssertFalse(shown.contains("Pomiń"), "once granted, Skip disappears")

        // Step 5: Clicking (primary button changed from Przyznaj -> Dalej, so 0.4 s settle applies)
        try await press("Dalej", in: window)
        XCTAssertEqual(pager.page, .screen, "N5: immediate press after Przyznaj -> Dalej is blocked during 0.4 s settle")
        clock += 0.5
        try await press("Dalej", in: window)
        XCTAssertEqual(pager.page, .clicking)
        clock += 0.5
        try await press("Otwórz Ustawienia", in: window)
        XCTAssertEqual(permissions.openedSettings.last, .accessibility)
        permissions.states[.accessibility] = .granted
        controller.refreshPermissionsForTesting()
        try await settle(window)
        clock += 0.5
        try await press("Dalej", in: window)
        XCTAssertEqual(pager.page, .microphone)

        // Step 6: Microphone (choose Apple Speech -> Hyperglide consent -> macOS mic + speech; Skip goes to Trial)
        clock += 0.5
        controller.voiceStateForTesting.select(.appleSpeech)
        try await settle(window)
        clock += 0.5
        try await press("Zezwól i włącz mikrofon", in: window)
        XCTAssertTrue(permissions.requested.contains(.microphone))
        try await press("Pomiń", in: window)
        XCTAssertEqual(pager.page, .trial)
        shown = try await texts(in: window)
        XCTAssertTrue(shown.contains("Wpisz: Pokaż komendy"))
    }

    func testStepThreeAIShowsAllFiveCategoriesAndSwitchesPrivacyNote() async throws {
        let settings = makeSettings(language: .polish)
        let controller = makeController(settings, initialPage: .ai)
        let window = controller.windowForTesting
        let flow = controller.flowForTesting
        defer { window.close() }
        try await settle(window)

        let initial = try await texts(in: window)
        for label in ["ChatGPT", "Claude", "OpenCode", "Klucz API", "Model na tym Macu"] {
            XCTAssertTrue(initial.contains { $0.contains(label) }, "Missing \(label) in \(initial)")
        }
        XCTAssertTrue(initial.contains("Wybrane AI dostaje Twoje polecenie i zrzut ekranu, gdy jest potrzebny do zadania."))

        flow.selectProvider(ModelPreset.ollama.id)
        try await settle(window)
        let localTexts = try await texts(in: window)
        XCTAssertTrue(localTexts.contains(L10n.tr("provider.privacy.local", language: .polish)), "\(localTexts)")
    }

    func testStepThreeShowsProviderPrivacyNoteAndUnencryptedHTTPWarningInPLAndEN() async throws {
        for language in [InterfaceLanguage.polish, .english] {
            let settings = makeSettings(language: language)
            let controller = makeController(settings, initialPage: .ai)
            let window = controller.windowForTesting
            let flow = controller.flowForTesting
            let draft = controller.draftSettingsForTesting
            defer { window.close() }
            try await settle(window)

            // Custom OpenAI over unencrypted http must show the exact privacyNote including http warning and host.
            flow.selectProvider(ModelPreset.customOpenAI.id)
            XCTAssertTrue(draft.setBaseURL("http://192.168.1.60:8000/v1", for: .customOpenAI))
            try await settle(window)
            let expectedHTTPNote = draft.privacyNote(for: .customOpenAI)
            XCTAssertTrue(expectedHTTPNote.contains("192.168.1.60"), expectedHTTPNote)
            XCTAssertTrue(expectedHTTPNote.contains(L10n.tr("provider.privacy.http_transport", language: language.resolved())),
                          expectedHTTPNote)
            let httpTexts = try await texts(in: window)
            XCTAssertTrue(httpTexts.contains(expectedHTTPNote), "\(language): \(httpTexts)")

            // Codex and OpenCode also show their provider-specific privacy notes.
            flow.selectProvider(ModelPreset.codex.id)
            try await settle(window)
            let codexTexts = try await texts(in: window)
            XCTAssertTrue(codexTexts.contains(L10n.tr("provider.privacy.codex", language: language.resolved())),
                          "\(language): \(codexTexts)")

            flow.selectProvider(ModelPreset.opencode.id)
            try await settle(window)
            let openCodeTexts = try await texts(in: window)
            XCTAssertTrue(openCodeTexts.contains(L10n.tr("provider.privacy.opencode", language: language.resolved())),
                          "\(language): \(openCodeTexts)")
        }
    }

    // MARK: - Launch policy table (all 5 rows x 3 launch kinds + menu)

    func testLaunchPolicyCoversEveryCombinationOfProfileAndLaunchKind() {
        // Row 1: Fresh profile
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .fresh, launch: .manual), .openWizard(step: .climate))
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .fresh, launch: .loginItem), .openNothing)
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .fresh, launch: .afterUpdate), .openNothing)
        XCTAssertEqual(OnboardingLaunchPolicy.menuAction(profile: .fresh),
                       OnboardingMenuAction(label: .setup, targetStep: .climate))

        // Row 2: Unfinished, closed halfway
        for step in OnboardingPage.allCases {
            XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .incomplete(step: step), launch: .manual),
                           .openWizard(step: step))
            XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .incomplete(step: step), launch: .loginItem),
                           .openNothing)
            XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .incomplete(step: step), launch: .afterUpdate),
                           .openNothing)
            XCTAssertEqual(OnboardingLaunchPolicy.menuAction(profile: .incomplete(step: step)),
                           OnboardingMenuAction(label: .finishStep(stepNumber: step.stepNumber, totalSteps: 7), targetStep: step))
        }

        // Row 3: Finished or skipped (even with missing permissions)
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .finished, launch: .manual), .showBarWithoutFocus)
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .finished, launch: .loginItem), .openNothing)
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .finished, launch: .afterUpdate), .openNothing)
        XCTAssertEqual(OnboardingLaunchPolicy.menuAction(profile: .finished),
                       OnboardingMenuAction(label: .setup, targetStep: .ai))

        // Row 4: Update with finished onboarding
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .updatedFinished, launch: .manual), .showBarWithoutFocus)
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .updatedFinished, launch: .loginItem), .openNothing)
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .updatedFinished, launch: .afterUpdate), .openNothing)
        XCTAssertEqual(OnboardingLaunchPolicy.menuAction(profile: .updatedFinished),
                       OnboardingMenuAction(label: .setup, targetStep: .ai))

        // Row 5: Update with unfinished onboarding
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .updatedIncomplete, launch: .manual), .openWizard(step: .ai))
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .updatedIncomplete, launch: .loginItem), .openNothing)
        XCTAssertEqual(OnboardingLaunchPolicy.decide(profile: .updatedIncomplete, launch: .afterUpdate), .openNothing)
        XCTAssertEqual(OnboardingLaunchPolicy.menuAction(profile: .updatedIncomplete),
                       OnboardingMenuAction(label: .finish, targetStep: .ai))
    }

    func testLaunchPolicyResolutionDetectsUpdateFromVersionAndExistingProfileWithoutVersion() {
        // 1. Brand new clean profile, manual start -> step 1.
        let (_, cleanDefaults) = makeDefaults("clean-launch")
        let clean = AppSettings(defaults: cleanDefaults, preferredLanguages: ["en-US"])
        XCTAssertFalse(clean.hasExistingProfileAtInit)
        let cleanRes = OnboardingLaunchPolicy.resolve(
            isOnboardingFinished: clean.isOnboardingFinished,
            savedStep: clean.onboardingStep,
            isLegacyIncomplete: clean.onboardingUpdatedIncomplete,
            lastLaunchedVersion: clean.lastLaunchedAppVersion,
            currentVersion: "0.6.0 (31)",
            hasExistingProfile: clean.hasExistingProfileAtInit,
            launchedAsLoginItem: false
        )
        XCTAssertEqual(cleanRes.profile, .fresh)
        XCTAssertEqual(cleanRes.launchKind, .manual)
        XCTAssertEqual(cleanRes.action, .openWizard(step: .climate))

        // 2. Fresh start after SettingsGuard ("Zacznij od nowych ustawień") -> still fresh, NOT an update!
        let (_, freshStartDefaults) = makeDefaults("guard-fresh")
        for (key, value) in AppSettings.strictPrivacy { freshStartDefaults.set(value, forKey: key) }
        freshStartDefaults.set("fresh-id-1", forKey: ControlledSettings.startedFreshKey)
        let freshStart = AppSettings(defaults: freshStartDefaults, preferredLanguages: ["en-US"])
        XCTAssertFalse(freshStart.hasExistingProfileAtInit)

        // 3. Existing Preview 8 profile without version number, completed -> update launch, opens nothing!
        let (_, p8DoneDefaults) = makeDefaults("p8-done")
        p8DoneDefaults.set(true, forKey: "hasCompletedOnboarding")
        p8DoneDefaults.set("sonnet", forKey: "model")
        let p8Done = AppSettings(defaults: p8DoneDefaults, preferredLanguages: ["en-US"])
        XCTAssertTrue(p8Done.hasExistingProfileAtInit)
        let p8DoneRes = OnboardingLaunchPolicy.resolve(
            isOnboardingFinished: p8Done.isOnboardingFinished,
            savedStep: p8Done.onboardingStep,
            isLegacyIncomplete: p8Done.onboardingUpdatedIncomplete,
            lastLaunchedVersion: p8Done.lastLaunchedAppVersion,
            currentVersion: "0.6.0 (31)",
            hasExistingProfile: p8Done.hasExistingProfileAtInit,
            launchedAsLoginItem: false
        )
        XCTAssertEqual(p8DoneRes.profile, .updatedFinished)
        XCTAssertEqual(p8DoneRes.launchKind, .afterUpdate)
        XCTAssertEqual(p8DoneRes.action, .openNothing)
        // Next manual launch after recording version -> bar without focus.
        p8Done.recordLaunchedVersion("0.6.0 (31)", markUpdatedIncomplete: false)
        let p8DoneNext = OnboardingLaunchPolicy.resolve(
            isOnboardingFinished: p8Done.isOnboardingFinished,
            savedStep: p8Done.onboardingStep,
            isLegacyIncomplete: p8Done.onboardingUpdatedIncomplete,
            lastLaunchedVersion: p8Done.lastLaunchedAppVersion,
            currentVersion: "0.6.0 (31)",
            hasExistingProfile: p8Done.hasExistingProfileAtInit,
            launchedAsLoginItem: false
        )
        XCTAssertEqual(p8DoneNext.profile, .finished)
        XCTAssertEqual(p8DoneNext.action, .showBarWithoutFocus)

        // 4. Existing Preview 8 profile without version number, incomplete with active AI ->
        // update launch opens nothing, menu = "Finish setup", next manual launch opens step AI keeping active AI!
        let (_, p8IncDefaults) = makeDefaults("p8-inc")
        p8IncDefaults.set("codex/gpt-6.3-astra", forKey: "model")
        p8IncDefaults.set("activated", forKey: "aiActivationState")
        p8IncDefaults.set(true, forKey: "migration.aiActivationState.v060")
        let p8Inc = AppSettings(defaults: p8IncDefaults, preferredLanguages: ["en-US"])
        XCTAssertTrue(p8Inc.hasExistingProfileAtInit)
        XCTAssertFalse(p8Inc.isOnboardingFinished)
        XCTAssertTrue(p8Inc.isAIActivated)
        let p8IncFirst = OnboardingLaunchPolicy.resolve(
            isOnboardingFinished: p8Inc.isOnboardingFinished,
            savedStep: p8Inc.onboardingStep,
            isLegacyIncomplete: p8Inc.onboardingUpdatedIncomplete,
            lastLaunchedVersion: p8Inc.lastLaunchedAppVersion,
            currentVersion: "0.6.0 (31)",
            hasExistingProfile: p8Inc.hasExistingProfileAtInit,
            launchedAsLoginItem: false
        )
        XCTAssertEqual(p8IncFirst.profile, .updatedIncomplete)
        XCTAssertEqual(p8IncFirst.launchKind, .afterUpdate)
        XCTAssertEqual(p8IncFirst.action, .openNothing)
        XCTAssertEqual(p8IncFirst.menu, OnboardingMenuAction(label: .finish, targetStep: .ai))

        p8Inc.recordLaunchedVersion("0.6.0 (31)", markUpdatedIncomplete: p8IncFirst.profile == .updatedIncomplete)
        let p8IncReloaded = AppSettings(defaults: p8IncDefaults, preferredLanguages: ["en-US"])
        let p8IncManual = OnboardingLaunchPolicy.resolve(
            isOnboardingFinished: p8IncReloaded.isOnboardingFinished,
            savedStep: p8IncReloaded.onboardingStep,
            isLegacyIncomplete: p8IncReloaded.onboardingUpdatedIncomplete,
            lastLaunchedVersion: p8IncReloaded.lastLaunchedAppVersion,
            currentVersion: "0.6.0 (31)",
            hasExistingProfile: p8IncReloaded.hasExistingProfileAtInit,
            launchedAsLoginItem: false
        )
        XCTAssertEqual(p8IncManual.profile, .updatedIncomplete)
        XCTAssertEqual(p8IncManual.launchKind, .manual)
        XCTAssertEqual(p8IncManual.action, .openWizard(step: .ai))
        XCTAssertTrue(p8IncReloaded.isAIActivated)
        XCTAssertEqual(p8IncReloaded.model, "codex/gpt-6.3-astra")

        // 5. Saved version differs from current -> update launch opens nothing.
        let (_, bumpedDefaults) = makeDefaults("version-bump")
        bumpedDefaults.set(true, forKey: "hasCompletedOnboarding")
        bumpedDefaults.set("0.6.0 (31)", forKey: "lastLaunchedAppVersion")
        let bumped = AppSettings(defaults: bumpedDefaults, preferredLanguages: ["en-US"])
        let bumpedRes = OnboardingLaunchPolicy.resolve(
            isOnboardingFinished: bumped.isOnboardingFinished,
            savedStep: bumped.onboardingStep,
            isLegacyIncomplete: bumped.onboardingUpdatedIncomplete,
            lastLaunchedVersion: bumped.lastLaunchedAppVersion,
            currentVersion: "0.6.0 (32)",
            hasExistingProfile: bumped.hasExistingProfileAtInit,
            launchedAsLoginItem: false
        )
        XCTAssertEqual(bumpedRes.launchKind, .afterUpdate)
        XCTAssertEqual(bumpedRes.action, .openNothing)
    }

    func testStatusItemMenuShowsExactLabelsForAllOnboardingStatesInPLAndEN() {
        let (_, defaults) = makeDefaults("status-menu-labels")
        let settings = makeSettings(defaults, language: .polish)
        let statusItem = StatusItemController(
            settings: settings,
            hotKeyName: "",
            onShowPanel: {},
            onStopTask: {},
            onNewConversation: {},
            onSettings: {},
            onSetup: {},
            onQuit: {},
            studioMode: GlideStudioMode(defaults: defaults)
        )
        defer { statusItem.removeStatusItemForTesting() }

        func menuTitles() -> [String] {
            statusItem.refreshLocalizedStrings()
            return (statusItem.menuForTesting?.items ?? []).filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title)
        }

        // Fresh profile
        XCTAssertTrue(menuTitles().contains("Konfiguracja i uprawnienia…"))
        settings.interfaceLanguage = .english
        XCTAssertTrue(menuTitles().contains("Setup & Permissions…"))

        // Updated incomplete (no saved 7-step progress)
        settings.recordLaunchedVersion("0.6.0 (31)", markUpdatedIncomplete: true)
        XCTAssertTrue(menuTitles().contains("Finish setup"))
        settings.interfaceLanguage = .polish
        XCTAssertTrue(menuTitles().contains("Dokończ konfigurację"))

        // Closed halfway at step 4 (Screen)
        settings.recordOnboardingStep(.screen)
        XCTAssertTrue(menuTitles().contains("Dokończ konfigurację (krok 4 z 7)"))
        settings.interfaceLanguage = .english
        XCTAssertTrue(menuTitles().contains("Finish setup (step 4 of 7)"))

        // Skipped entire setup -> back to standard setup label
        settings.markOnboardingSkipped()
        XCTAssertTrue(menuTitles().contains("Setup & Permissions…"))
        settings.interfaceLanguage = .polish
        XCTAssertTrue(menuTitles().contains("Konfiguracja i uprawnienia…"))
    }

    // MARK: - Three exits & "Odrzucić zmiany?" only for unsaved typed API key

    func testThreeExitsAndDiscardPromptOnlyOnUnsavedAPIKey() async throws {
        let (domainName, defaults) = makeDefaults("three-exits")
        let settings = makeSettings(defaults, language: .polish)
        let (keys, storage) = makeKeys(settings)
        var skippedSetupCalls = 0
        let controller = makeController(settings, keys: keys)
        controller.onSkipSetup = { skippedSetupCalls += 1 }
        let window = controller.windowForTesting
        let pager = controller.pagerForTesting
        let flow = controller.flowForTesting
        defer { window.close() }
        try await settle(window)

        // 1. Bottom "Pomiń" skips ONE step (1 -> 2 -> 3).
        XCTAssertEqual(pager.page, .climate)
        try await press("Pomiń", in: window)
        XCTAssertEqual(pager.page, .presence)
        XCTAssertEqual(settings.onboardingStep, .presence)
        try await press("Pomiń", in: window)
        XCTAssertEqual(pager.page, .ai)
        XCTAssertEqual(settings.onboardingStep, .ai)

        // 2. Selecting provider & editing non-key fields (model/baseURL) does NOT trigger discard prompt on Esc/close!
        flow.selectProvider(ModelPreset.openai.id)
        controller.draftSettingsForTesting.model = "openai/gpt-4.1"
        XCTAssertFalse(flow.hasUnsavedTypedAPIKey)
        XCTAssertTrue(flow.shouldCloseWindow(), "closing without a typed API key must not prompt")
        XCTAssertNil(flow.pendingDiscardAction)
        XCTAssertEqual(settings.onboardingAIDraftProvider, ModelPreset.openai.id)
        XCTAssertFalse(settings.isAIActivated, "draft provider never activates AI")

        // 3. Typing an unsaved API key DOES trigger discard prompt on close, Skip setup, Skip step, and provider switch.
        flow.providerState.keyDraft = "sk-secret-never-on-disk-123"
        XCTAssertTrue(flow.hasUnsavedTypedAPIKey)

        // Secret API key must NEVER appear anywhere in UserDefaults!
        let persisted = defaults.persistentDomain(forName: domainName) ?? [:]
        XCTAssertFalse(String(describing: persisted).contains("sk-secret-never-on-disk-123"),
                       "typed API key must never hit UserDefaults")
        XCTAssertNil(storage.value(ModelPreset.openai.id), "typed API key must not be in Keychain before save")

        // Close / Esc asks -> Keep editing keeps the key.
        XCTAssertFalse(controller.requestClose())
        XCTAssertEqual(flow.pendingDiscardAction, .closeWindow)
        flow.cancelDiscard()
        XCTAssertEqual(flow.providerState.keyDraft, "sk-secret-never-on-disk-123")

        // Switching provider asks -> Keep editing keeps the key.
        flow.selectProvider(ModelPreset.anthropic.id)
        XCTAssertEqual(flow.pendingDiscardAction, .selectProvider(ModelPreset.anthropic.id))
        flow.cancelDiscard()
        XCTAssertEqual(flow.selectedProviderTag, ModelPreset.openai.id)

        // Bottom "Pomiń na razie" asks -> Keep editing keeps the key.
        flow.skipAIStep()
        XCTAssertEqual(flow.pendingDiscardAction, .skipAIStep)
        flow.cancelDiscard()
        XCTAssertEqual(pager.page, .ai)

        // Top-right "Pomiń konfigurację" asks -> Confirm discards key, finishes as skipped, never saves key.
        flow.requestSkipSetup()
        XCTAssertEqual(flow.pendingDiscardAction, .skipSetup)
        flow.confirmDiscard()
        XCTAssertEqual(skippedSetupCalls, 1)
        XCTAssertEqual(flow.providerState.keyDraft, "")
        XCTAssertNil(storage.value(ModelPreset.openai.id))
        XCTAssertTrue(settings.isOnboardingFinished)
        XCTAssertEqual(settings.onboardingOutcome, .skipped)
        XCTAssertNil(settings.onboardingStep)
        XCTAssertEqual(settings.onboardingAIDraftProvider, "")
        XCTAssertFalse(settings.isAIActivated)
        // Reloaded after restart: stays skipped and never activates AI or returns automatically.
        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        XCTAssertTrue(reloaded.isOnboardingFinished)
        XCTAssertEqual(reloaded.onboardingOutcome, .skipped)
        XCTAssertFalse(reloaded.isAIActivated)
        XCTAssertFalse(reloaded.needsSetup(missingRequiredPermissions: true))
    }

    func testMacOSCloseDropsUnsavedAPIKeyWithoutTouchingDiskAndPreservesStepAndAIDraft() {
        let (domainName, defaults) = makeDefaults("macos-close-drop-key")
        let settings = makeSettings(defaults, language: .polish)
        let (keys, storage) = makeKeys(settings)

        do {
            let controller = makeController(settings, keys: keys)
            controller.pagerForTesting.go(to: .ai)
            controller.flowForTesting.selectProvider(ModelPreset.openai.id)
            controller.flowForTesting.providerState.keyDraft = "sk-transient-only-in-ram"
            // Simulate macOS closing the window / process terminating without user confirmation.
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.windowForTesting))
            XCTAssertEqual(controller.flowForTesting.providerState.keyDraft, "")
        }

        let persisted = defaults.persistentDomain(forName: domainName) ?? [:]
        XCTAssertFalse(String(describing: persisted).contains("sk-transient-only-in-ram"))
        XCTAssertNil(storage.value(ModelPreset.openai.id))

        // Relaunching loads the exact saved step and non-secret AI draft, with NO key and AI still inactive.
        let restarted = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        XCTAssertFalse(restarted.isOnboardingFinished)
        XCTAssertEqual(restarted.onboardingStep, .ai)
        XCTAssertEqual(restarted.onboardingAIDraftProvider, ModelPreset.openai.id)
        XCTAssertFalse(restarted.isAIActivated)
        XCTAssertNil(defaults.object(forKey: "hasCompletedOnboarding"),
                     "hasCompletedOnboarding must never be written as false")
    }

    // MARK: - Reopened wizard preserves active AI and never returns on its own

    func testReopenedWizardShowsCurrentSettingsAndNeverModifiesActiveAIUnlessExplicitlyChanged() async throws {
        let (_, defaults) = makeDefaults("reopen-preserves-ai")
        let settings = makeSettings(defaults, language: .polish)
        settings.activateAI(model: "sonnet")
        settings.markOnboardingCompleted()
        let (keys, _) = makeKeys(settings)

        let controller = makeController(settings, keys: keys)
        let window = controller.windowForTesting
        let pager = controller.pagerForTesting
        let flow = controller.flowForTesting
        defer { window.close() }
        try await settle(window)

        // Opens at step AI showing active Claude, primary button is "Dalej" and enabled.
        XCTAssertEqual(pager.page, .ai)
        XCTAssertEqual(flow.selectedProviderTag, AppSettings.claudeProviderID)
        XCTAssertTrue(flow.isSelectedProviderAlreadyActive)
        XCTAssertTrue(flow.canPrimaryActionOnAIStep)

        // Browsing another provider then clicking "Pomiń na razie" leaves active AI intact!
        flow.selectProvider(ModelPreset.openai.id)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.onboardingAIDraftProvider, "", "reopened finished wizard does not write draft key")
        flow.skipAIStep()
        XCTAssertEqual(pager.page, .screen)
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.model, "sonnet")

        // Closing halfway or clicking "Pomiń konfigurację" leaves finished state and active AI intact.
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        XCTAssertTrue(settings.isOnboardingFinished)
        XCTAssertNil(settings.onboardingStep)
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.model, "sonnet")

        // Reopen again and click "Pomiń konfigurację": active AI AND completed outcome stay untouched.
        let second = makeController(settings, keys: keys)
        defer { second.windowForTesting.close() }
        second.flowForTesting.requestSkipSetup()
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertTrue(settings.isOnboardingFinished)
        XCTAssertEqual(settings.onboardingOutcome, .completed, "Skip setup on completed profile must not overwrite outcome")

        // Explicit choice of another ready provider changes active AI.
        let third = makeController(settings, keys: keys)
        defer { third.windowForTesting.close() }
        third.flowForTesting.selectProvider(ModelPreset.openai.id)
        third.flowForTesting.providerState.keyDraft = "sk-valid-new-key"
        third.flowForTesting.connectAIAndAdvance()
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.providerID, ModelPreset.openai.id)
        XCTAssertEqual(third.pagerForTesting.page, .screen)
    }

    // MARK: - Controlled keys, never false onboarded, save failure banner

    func testNewKeysAreControlledNeverRemovedAndHasCompletedOnboardingNeverWritesFalse() {
        let newKeys = [
            "onboardingOutcome",
            "onboardingCurrentStep",
            "onboardingAIDraftProvider",
            "onboardingUpdatedIncomplete",
            "lastLaunchedAppVersion",
        ]
        for key in newKeys {
            XCTAssertTrue(AppSettings.savedKeys.contains(key), "Missing in savedKeys: \(key)")
            XCTAssertTrue(ControlledSettings.keys.contains(key), "Missing in ControlledSettings: \(key)")
        }

        let (_, defaults) = makeDefaults("controlled-terminal-values")
        let settings = makeSettings(defaults, language: .polish)
        settings.hasCompletedOnboarding = false
        XCTAssertNil(defaults.object(forKey: "hasCompletedOnboarding"),
                     "hasCompletedOnboarding must never be stored as false")

        settings.recordLaunchedVersion("0.6.0 (31)", markUpdatedIncomplete: true)
        XCTAssertEqual(defaults.object(forKey: "onboardingUpdatedIncomplete") as? Bool, true)
        settings.recordOnboardingStep(.ai)
        settings.recordOnboardingAIDraft(ModelPreset.openai.id)
        settings.markOnboardingCompleted()

        // Terminal values stay present (never removed) so SettingsGuard never sees a false unread key.
        XCTAssertEqual(defaults.string(forKey: "onboardingOutcome"), "completed")
        XCTAssertEqual(defaults.string(forKey: "onboardingCurrentStep"), "")
        XCTAssertEqual(defaults.string(forKey: "onboardingAIDraftProvider"), "")
        XCTAssertEqual(defaults.object(forKey: "onboardingUpdatedIncomplete") as? Bool, false)
        XCTAssertEqual(defaults.string(forKey: "lastLaunchedAppVersion"), "0.6.0 (31)")
        XCTAssertEqual(defaults.object(forKey: "hasCompletedOnboarding") as? Bool, true)
    }

    func testSaveFailureBannerAppearsOnWizardPageInPLAndEN() async throws {
        for (language, expectedTitle, expectedAdvice) in [
            (InterfaceLanguage.polish, "Nie udało się zapisać ustawień", "Uruchom Maca ponownie."),
            (InterfaceLanguage.english, "Couldn't save settings", "Restart your Mac."),
        ] {
            let settings = makeSettings(language: language)
            let saveStatus = SettingsSaveStatus()
            saveStatus.update(saveFailed: true, markerSaveFailed: false, damagedPrivacyMarkers: false)
            let controller = makeController(settings, saveStatus: saveStatus)
            let window = controller.windowForTesting
            defer { window.close() }
            try await settle(window, milliseconds: 120)

            let shown = try await texts(in: window)
            XCTAssertTrue(shown.contains { $0.contains(expectedTitle) }, "\(language): \(shown)")
            XCTAssertTrue(shown.contains { $0.contains(expectedAdvice) }, "\(language): \(shown)")
            XCTAssertGreaterThan(controller.pagerForTesting.extraHeight, 0)
        }
    }

    // MARK: - Keyboard, VoiceOver traits, and Reduce Motion

    func testKeyboardNavigationVoiceOverAndReduceMotionSupport() async throws {
        let settings = makeSettings(language: .polish)
        let controller = makeController(settings)
        let window = controller.windowForTesting
        let pager = controller.pagerForTesting
        let flow = controller.flowForTesting
        defer { window.close() }
        try await settle(window)

        var clock: TimeInterval = 100
        pager.now = { clock }

        // Return advances step 1 -> step 2 -> step 3 when spaced past the 0.4 s cooldown.
        func pressKey(_ chars: String, keyCode: UInt16, isARepeat: Bool = false) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: clock,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: isARepeat, keyCode: keyCode
            ))
            _ = window.performKeyEquivalent(with: event)
            try await settle(window, milliseconds: 80)
        }

        try await pressKey("\r", keyCode: 36)
        XCTAssertEqual(pager.page, .presence)
        // Within 0.4 s: Return does nothing.
        clock += 0.2
        try await pressKey("\r", keyCode: 36)
        XCTAssertEqual(pager.page, .presence)
        // Past 0.4 s: Return advances to step 3.
        clock += 0.3
        try await pressKey("\r", keyCode: 36)
        XCTAssertEqual(pager.page, .ai)

        // VoiceOver: step counter, heading, and selected AI category are exposed in accessibility tree.
        flow.selectProvider(AppSettings.claudeProviderID)
        try await settle(window)
        let a11yTexts = try await texts(in: window)
        XCTAssertTrue(a11yTexts.contains("3 z 7"))
        XCTAssertTrue(a11yTexts.contains("Z jakim AI mam pracować?"))
        XCTAssertTrue(a11yTexts.contains { $0.contains("Claude") })

        // Esc closes cleanly when no API key is typed.
        XCTAssertTrue(controller.requestClose())
        XCTAssertNil(flow.pendingDiscardAction)

        // Reduce motion: fade animation uses opacity only and page slot slide offset is disabled by OnboardingMotion.
        XCTAssertEqual(OnboardingMotion.fade(entering: true, reduceMotion: true), .easeInOut(duration: 0.2))
    }

    // MARK: - 0.4 s cooldown and key-repeat rejection across all 7 steps

    func testHeldReturnAndDoubleClickNeverTriggerTwoDecisionsAcrossAllSevenSteps() async throws {
        // Scenario A: unfinished wizard with saved "claude" draft and ready Claude Code.
        // Holding Return on step 1 must move only 1 -> 2 and never activate AI or request Screen Recording.
        let settings = makeSettings(language: .polish)
        settings.recordOnboardingStep(.climate)
        settings.recordOnboardingAIDraft(AppSettings.claudeProviderID)
        let perms = StubPermissions()
        let readyClaude = ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true, authMethod: "claude.ai")
        let controller = makeController(settings, initialPage: .climate, permissions: perms, claude: readyClaude)
        let window = controller.windowForTesting
        let pager = controller.pagerForTesting
        defer { window.close() }
        var clock: TimeInterval = 500
        pager.now = { clock }
        try await settle(window)

        func keyEvent(_ ch: String, code: UInt16, rep: Bool) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: clock,
                windowNumber: window.windowNumber, context: nil,
                characters: ch, charactersIgnoringModifiers: ch, isARepeat: rep, keyCode: code
            )!
        }

        // First press moves 1 -> 2; subsequent repeats (even spaced out past 0.4 s!) must NEVER fire.
        for i in 0..<8 {
            if i == 5 { clock += 5.0 }
            _ = window.performKeyEquivalent(with: keyEvent("\r", code: 36, rep: i > 0))
            try await settle(window, milliseconds: 40)
        }
        XCTAssertEqual(pager.page, .presence, "held Return must advance only once")
        XCTAssertEqual(settings.aiActivationState, .unconfigured, "held Return must never activate AI")
        XCTAssertTrue(perms.requested.isEmpty, "held Return must never trigger macOS permission prompts")

        // Repeated Space key is also always rejected.
        XCTAssertFalse(pager.acceptsPrimaryAction(keyEvent(" ", code: 49, rep: true)))
        XCTAssertFalse(pager.acceptsPrimaryAction(keyEvent("\r", code: 36, rep: true)))

        // Across all 7 steps: primary action is blocked during the 0.4 s cooldown after entering any step,
        // and allowed once 0.4 s has passed.
        for page in OnboardingPage.allCases {
            pager.go(to: page == .climate ? .presence : .climate)
            pager.go(to: page)
            XCTAssertFalse(pager.acceptsPrimaryAction(nil), "step \(page) blocked at 0 s")
            XCTAssertFalse(pager.acceptsPrimaryAction(keyEvent("\r", code: 36, rep: false)), "step \(page) Return blocked at 0 s")
            XCTAssertFalse(pager.acceptsPrimaryAction(keyEvent(" ", code: 49, rep: false)), "step \(page) Space blocked at 0 s")
            clock += 0.39
            XCTAssertFalse(pager.acceptsPrimaryAction(nil), "step \(page) still blocked at 0.39 s")
            clock += 0.02
            XCTAssertTrue(pager.acceptsPrimaryAction(nil), "step \(page) allowed at 0.41 s")
            XCTAssertTrue(pager.acceptsPrimaryAction(keyEvent("\r", code: 36, rep: false)), "step \(page) Return allowed at 0.41 s")
            XCTAssertFalse(pager.acceptsPrimaryAction(keyEvent("\r", code: 36, rep: true)), "step \(page) repeat always blocked")
        }

        // Scenario B: double-clicking "Dalej" on step 3 (active AI) must not click "Przyznaj" on step 4.
        let s2 = makeSettings(language: .polish)
        s2.activateAI(model: "sonnet")
        s2.markOnboardingCompleted()
        let perms2 = StubPermissions()
        let c2 = makeController(s2, initialPage: .ai, permissions: perms2, claude: readyClaude)
        let w2 = c2.windowForTesting
        let p2 = c2.pagerForTesting
        defer { w2.close() }
        var clock2: TimeInterval = 700
        p2.now = { clock2 }
        try await settle(w2)

        let click1 = NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: clock2,
            windowNumber: w2.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0
        )!
        let click2 = NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: clock2 + 0.1,
            windowNumber: w2.windowNumber, context: nil, eventNumber: 2, clickCount: 2, pressure: 0
        )!
        XCTAssertTrue(p2.acceptsPrimaryAction(click1))
        c2.flowForTesting.connectAIAndAdvance()
        XCTAssertEqual(p2.page, .screen)
        clock2 += 0.1
        XCTAssertFalse(p2.acceptsPrimaryAction(click2), "second click of double-click must not fire step 4 Grant")
        XCTAssertTrue(perms2.requested.isEmpty)
    }

    // MARK: - End-to-end AppDelegate launch wiring, full resolve matrix, and reopen

    func testResolveMatrixCoversAllStatesLoginItemAndVersionEdgeCases() {
        struct Case {
            let label: String
            let finished: Bool
            let step: OnboardingPage?
            let legacy: Bool
            let lastVersion: String
            let currentVersion: String
            let existing: Bool
            let loginItem: Bool
            let expectedProfile: OnboardingProfileState
            let expectedLaunch: OnboardingLaunchKind
            let expectedAction: OnboardingLaunchAction
        }

        let cases: [Case] = [
            // Login item ALWAYS opens nothing, across every profile and version state.
            .init(label: "fresh-login", finished: false, step: nil, legacy: false, lastVersion: "", currentVersion: "0.6.0 (31)",
                  existing: false, loginItem: true, expectedProfile: .fresh, expectedLaunch: .loginItem, expectedAction: .openNothing),
            .init(label: "incomplete-login", finished: false, step: .screen, legacy: false, lastVersion: "0.6.0 (31)", currentVersion: "0.6.0 (31)",
                  existing: true, loginItem: true, expectedProfile: .incomplete(step: .screen), expectedLaunch: .loginItem, expectedAction: .openNothing),
            .init(label: "finished-login", finished: true, step: nil, legacy: false, lastVersion: "0.6.0 (31)", currentVersion: "0.6.0 (31)",
                  existing: true, loginItem: true, expectedProfile: .finished, expectedLaunch: .loginItem, expectedAction: .openNothing),
            .init(label: "updated-finished-login", finished: true, step: nil, legacy: false, lastVersion: "0.6.0 (30)", currentVersion: "0.6.0 (31)",
                  existing: true, loginItem: true, expectedProfile: .updatedFinished, expectedLaunch: .loginItem, expectedAction: .openNothing),
            .init(label: "updated-incomplete-login", finished: false, step: nil, legacy: false, lastVersion: "", currentVersion: "0.6.0 (31)",
                  existing: true, loginItem: true, expectedProfile: .updatedIncomplete, expectedLaunch: .loginItem, expectedAction: .openNothing),

            // Version changes: upgrade, downgrade, "dev", and saved step + new version -> all .afterUpdate -> .openNothing!
            .init(label: "downgrade", finished: true, step: nil, legacy: false, lastVersion: "0.6.0 (32)", currentVersion: "0.6.0 (31)",
                  existing: true, loginItem: false, expectedProfile: .updatedFinished, expectedLaunch: .afterUpdate, expectedAction: .openNothing),
            .init(label: "dev-version", finished: true, step: nil, legacy: false, lastVersion: "0.6.0 (31)", currentVersion: "dev",
                  existing: true, loginItem: false, expectedProfile: .updatedFinished, expectedLaunch: .afterUpdate, expectedAction: .openNothing),
            .init(label: "saved-step-new-version", finished: false, step: .clicking, legacy: false, lastVersion: "0.6.0 (31)", currentVersion: "0.6.0 (32)",
                  existing: true, loginItem: false, expectedProfile: .incomplete(step: .clicking), expectedLaunch: .afterUpdate, expectedAction: .openNothing),
            .init(label: "saved-step-same-version", finished: false, step: .clicking, legacy: false, lastVersion: "0.6.0 (32)", currentVersion: "0.6.0 (32)",
                  existing: true, loginItem: false, expectedProfile: .incomplete(step: .clicking), expectedLaunch: .manual, expectedAction: .openWizard(step: .clicking)),
        ]

        for entry in cases {
            let res = OnboardingLaunchPolicy.resolve(
                isOnboardingFinished: entry.finished,
                savedStep: entry.step,
                isLegacyIncomplete: entry.legacy,
                lastLaunchedVersion: entry.lastVersion,
                currentVersion: entry.currentVersion,
                hasExistingProfile: entry.existing,
                launchedAsLoginItem: entry.loginItem
            )
            XCTAssertEqual(res.profile, entry.expectedProfile, entry.label)
            XCTAssertEqual(res.launchKind, entry.expectedLaunch, entry.label)
            XCTAssertEqual(res.action, entry.expectedAction, entry.label)
        }
    }

    func testAppDelegatePerformInitialLaunchWiresAppleEventToUIActions() {
        let normalOpen = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        let loginOpen = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        loginOpen.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
            forKeyword: AEKeyword(keyAEPropData)
        )

        func run(_ settings: AppSettings, version: String, event: NSAppleEventDescriptor?) -> (wizard: [OnboardingPage], bar: Int) {
            var wizard: [OnboardingPage] = []
            var bar = 0
            AppDelegate.performInitialLaunch(
                settings: settings,
                currentVersion: version,
                appleEvent: event,
                openWizard: { wizard.append($0) },
                showBarWithoutFocus: { bar += 1 }
            )
            return (wizard, bar)
        }

        // Mutation (a) guard: login item launch opens NOTHING for fresh, incomplete, and finished profiles.
        do {
            let (_, d1) = makeDefaults("launch-login-fresh")
            let fresh = AppSettings(defaults: d1, preferredLanguages: ["en-US"])
            let r1 = run(fresh, version: "0.6.0 (31)", event: loginOpen)
            XCTAssertEqual(r1.wizard, [], "login item on fresh profile must not open wizard")
            XCTAssertEqual(r1.bar, 0, "login item on fresh profile must not open bar")

            let (_, d2) = makeDefaults("launch-login-inc")
            d2.set("0.6.0 (31)", forKey: "lastLaunchedAppVersion")
            d2.set("screen", forKey: "onboardingCurrentStep")
            let inc = AppSettings(defaults: d2, preferredLanguages: ["en-US"])
            let r2 = run(inc, version: "0.6.0 (31)", event: loginOpen)
            XCTAssertEqual(r2.wizard, [], "login item on incomplete profile must not open wizard")
            XCTAssertEqual(r2.bar, 0, "login item on incomplete profile must not open bar")

            let (_, d3) = makeDefaults("launch-login-fin")
            d3.set("0.6.0 (31)", forKey: "lastLaunchedAppVersion")
            d3.set(true, forKey: "hasCompletedOnboarding")
            let fin = AppSettings(defaults: d3, preferredLanguages: ["en-US"])
            let r3 = run(fin, version: "0.6.0 (31)", event: loginOpen)
            XCTAssertEqual(r3.wizard, [], "login item on finished profile must not open wizard")
            XCTAssertEqual(r3.bar, 0, "login item on finished profile must not open bar")
        }

        // Mutation (b) guard: finished user on manual start gets the bar without focus, NEVER the wizard.
        do {
            let (_, d) = makeDefaults("launch-manual-finished")
            d.set(true, forKey: "hasCompletedOnboarding")
            d.set("0.6.0 (31)", forKey: "lastLaunchedAppVersion")
            let finished = AppSettings(defaults: d, preferredLanguages: ["en-US"])
            let res = run(finished, version: "0.6.0 (31)", event: normalOpen)
            XCTAssertEqual(res.wizard, [], "finished user must never see wizard on manual launch")
            XCTAssertEqual(res.bar, 1, "finished user gets bar without focus on manual launch")
        }

        // Mutation (c) guard: first launch after update (version bump OR legacy profile without version) opens NOTHING.
        do {
            let (_, dBump) = makeDefaults("launch-update-bump")
            dBump.set(true, forKey: "hasCompletedOnboarding")
            dBump.set("0.6.0 (30)", forKey: "lastLaunchedAppVersion")
            let bumped = AppSettings(defaults: dBump, preferredLanguages: ["en-US"])
            let rBump = run(bumped, version: "0.6.0 (31)", event: normalOpen)
            XCTAssertEqual(rBump.wizard, [], "update launch must not open wizard")
            XCTAssertEqual(rBump.bar, 0, "update launch must not open bar or take focus")
            XCTAssertEqual(bumped.lastLaunchedAppVersion, "0.6.0 (31)")

            let (_, dLegacy) = makeDefaults("launch-update-legacy")
            dLegacy.set(true, forKey: "hasCompletedOnboarding")
            dLegacy.set("sonnet", forKey: "model")
            let legacy = AppSettings(defaults: dLegacy, preferredLanguages: ["en-US"])
            let rLegacy = run(legacy, version: "0.6.0 (31)", event: normalOpen)
            XCTAssertEqual(rLegacy.wizard, [], "existing profile without version is an update launch and must open nothing")
            XCTAssertEqual(rLegacy.bar, 0, "existing profile without version must not open bar")
            XCTAssertEqual(legacy.lastLaunchedAppVersion, "0.6.0 (31)")
        }

        // Positive manual checks: fresh -> step 1, incomplete(step 4) -> step 4.
        do {
            let (_, dFresh) = makeDefaults("launch-manual-fresh")
            let fresh = AppSettings(defaults: dFresh, preferredLanguages: ["en-US"])
            let rFresh = run(fresh, version: "0.6.0 (31)", event: normalOpen)
            XCTAssertEqual(rFresh.wizard, [.climate])
            XCTAssertEqual(rFresh.bar, 0)

            let (_, dInc) = makeDefaults("launch-manual-inc")
            dInc.set("0.6.0 (31)", forKey: "lastLaunchedAppVersion")
            dInc.set("screen", forKey: "onboardingCurrentStep")
            let inc = AppSettings(defaults: dInc, preferredLanguages: ["en-US"])
            let rInc = run(inc, version: "0.6.0 (31)", event: normalOpen)
            XCTAssertEqual(rInc.wizard, [.screen])
            XCTAssertEqual(rInc.bar, 0)
        }
    }

    func testAppDelegatePerformReopenResumesUnfinishedWizardAndOpensBarWhenFinished() {
        func reopen(_ settings: AppSettings) -> (wizardStep: OnboardingPage?, barOpened: Bool) {
            var wizardStep: OnboardingPage?
            var barOpened = false
            AppDelegate.performReopen(
                settings: settings,
                openWizard: { wizardStep = OnboardingLaunchPolicy.menuAction(for: settings).targetStep },
                showBar: { barOpened = true }
            )
            return (wizardStep, barOpened)
        }

        // Fresh -> opens wizard at step 1
        let (_, d1) = makeDefaults("reopen-fresh")
        let fresh = AppSettings(defaults: d1, preferredLanguages: ["en-US"])
        XCTAssertEqual(reopen(fresh).wizardStep, .climate)
        XCTAssertFalse(reopen(fresh).barOpened)

        // Closed halfway at step 4 -> opens wizard at step 4
        fresh.recordOnboardingStep(.screen)
        let rMid = reopen(fresh)
        XCTAssertEqual(rMid.wizardStep, .screen)
        XCTAssertFalse(rMid.barOpened)

        // Updated incomplete -> opens wizard at step AI
        let (_, d2) = makeDefaults("reopen-updated-inc")
        let updatedInc = AppSettings(defaults: d2, preferredLanguages: ["en-US"])
        updatedInc.recordLaunchedVersion("0.6.0 (31)", markUpdatedIncomplete: true)
        let rUpd = reopen(updatedInc)
        XCTAssertEqual(rUpd.wizardStep, .ai)
        XCTAssertFalse(rUpd.barOpened)

        // Completed -> opens bar, not wizard
        fresh.markOnboardingCompleted()
        let rDone = reopen(fresh)
        XCTAssertNil(rDone.wizardStep)
        XCTAssertTrue(rDone.barOpened)

        // Skipped -> opens bar, not wizard
        updatedInc.markOnboardingSkipped()
        let rSkip = reopen(updatedInc)
        XCTAssertNil(rSkip.wizardStep)
        XCTAssertTrue(rSkip.barOpened)
    }

    // MARK: - Evidence screenshots (all 7 steps PL & EN + states)

    func testRenderEvidenceScreenshotsWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["HG_ONB_EVIDENCE_07"], !path.isEmpty else {
            throw XCTSkip("manual evidence capture (set HG_ONB_EVIDENCE_07)")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        func save(_ window: NSWindow, _ name: String) {
            let result = window.uiDebugSnapshot(to: folder.appendingPathComponent("\(name).png"))
            XCTAssertTrue(result.hasPrefix("window "), result)
        }

        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            let settings = makeSettings(language: language)
            let permissions = StubPermissions()
            permissions.states = [
                .screenRecording: .denied,
                .accessibility: .denied,
                .microphone: .notDetermined,
                .speechRecognition: .notDetermined,
            ]
            let saveStatus = SettingsSaveStatus()
            let controller = makeController(
                settings,
                permissions: permissions,
                claude: ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true, authMethod: "claude.ai"),
                saveStatus: saveStatus
            )
            let window = controller.windowForTesting
            let pager = controller.pagerForTesting
            let flow = controller.flowForTesting
            defer { window.close() }

            // 1. Climate
            pager.go(to: .climate)
            try await settle(window, milliseconds: 500)
            save(window, "step1-climate-\(code)")

            // 2. Presence
            pager.go(to: .presence)
            try await settle(window, milliseconds: 500)
            save(window, "step2-presence-\(code)")

            // 3. AI (nothing selected)
            pager.go(to: .ai)
            try await settle(window, milliseconds: 500)
            save(window, "step3-ai-empty-\(code)")

            // 3b. AI (Claude ready)
            flow.selectProvider(AppSettings.claudeProviderID)
            try await settle(window, milliseconds: 500)
            save(window, "step3-ai-claude-ready-\(code)")

            // 3c. AI (API key OpenAI)
            flow.selectProvider(ModelPreset.openai.id)
            try await settle(window, milliseconds: 500)
            save(window, "step3-ai-apikey-\(code)")

            // 3d. AI (Local Ollama)
            flow.selectProvider(ModelPreset.ollama.id)
            try await settle(window, milliseconds: 500)
            save(window, "step3-ai-local-\(code)")

            // Reset AI selection cleanly without leaving draft noise
            flow.selectProvider("")

            // 4. Screen (not granted)
            pager.go(to: .screen)
            try await settle(window, milliseconds: 400)
            save(window, "step4-screen-\(code)")

            // 4b. Screen (granted)
            permissions.states[.screenRecording] = .granted
            controller.refreshPermissionsForTesting()
            try await settle(window, milliseconds: 400)
            save(window, "step4-screen-granted-\(code)")

            // 5. Clicking
            pager.go(to: .clicking)
            try await settle(window, milliseconds: 400)
            save(window, "step5-clicking-\(code)")

            // 6. Microphone
            pager.go(to: .microphone)
            try await settle(window, milliseconds: 400)
            save(window, "step6-microphone-\(code)")

            // 7. Trial
            pager.go(to: .trial)
            try await settle(window, milliseconds: 400)
            save(window, "step7-trial-\(code)")

            // Save error banner state on Step 3
            pager.go(to: .ai)
            saveStatus.update(saveFailed: true, markerSaveFailed: false, damagedPrivacyMarkers: false)
            try await settle(window, milliseconds: 400)
            save(window, "state-save-error-\(code)")
            saveStatus.update(saveFailed: false, markerSaveFailed: false, damagedPrivacyMarkers: false)
        }
    }
}
