import Combine
import Foundation
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// A Claude Code check that answers only when the test says so, in the order the checks started (a cancelled one
/// too, which is how a late answer arrives).
@MainActor
private final class SleepingClaudeCheck {
    private(set) var paths: [String] = []
    private(set) var answered = 0
    private var waiting: [CheckedContinuation<ClaudeStatus, Never>] = []

    func check(_ path: String) async -> ClaudeStatus {
        paths.append(path)
        let status = await withCheckedContinuation { waiting.append($0) }
        answered += 1
        return status
    }

    func answer(_ status: ClaudeStatus, file: StaticString = #filePath, line: UInt = #line) {
        guard !waiting.isEmpty else {
            XCTFail("no check is waiting for an answer", file: file, line: line)
            return
        }
        waiting.removeFirst().resume(returning: status)
    }
}

@MainActor
private final class GrantedPermissions: PermissionsProviding {
    func state(_ kind: PermissionKind) -> PermissionState { .granted }
    func request(_ kind: PermissionKind) async -> PermissionState { .granted }
    func openSystemSettings(_ kind: PermissionKind) {}
}

@MainActor
final class ClaudeStatusTests: XCTestCase {
    private var suites: [String] = []
    private var subscriptions: Set<AnyCancellable> = []

    override func tearDown() {
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        subscriptions = []
        super.tearDown()
    }

    private func makeSettings(_ label: String) -> AppSettings {
        let suite = "app.hyperglide.tests.claude-status.\(label).\(UUID().uuidString)"
        suites.append(suite)
        let defaults = InMemoryDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.claudePath = "/a/claude"
        return settings
    }

    private func makeKeys(_ settings: AppSettings) -> APIKeyStore {
        APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] },
                    address: { [weak settings] in settings?.keyAddress(for: $0) })
    }

    private func ready(_ path: String) -> ClaudeStatus {
        ClaudeStatus(cliPath: path, version: "2.1.0", loggedIn: true, authMethod: "claude.ai")
    }

    /// Every result the model ever stored, to show a late answer never was.
    private func record(_ claude: UIClaudeStatusModel) -> () -> [ClaudeStatus] {
        var seen: [ClaudeStatus] = []
        claude.$status.compactMap { $0 }.sink { seen.append($0) }.store(in: &subscriptions)
        return { seen }
    }

    /// Waits for state the main actor sets, at most `eventually`'s limit, instead of a fixed pause.
    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        try? await eventually(condition)
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testATypedPathRunsOnlyOnReCheckAndOnlyAFinishedCheckOfThatPathActivates() async {
        let settings = makeSettings("typed-path")
        settings.skipAI()
        let checks = SleepingClaudeCheck()
        let claude = UIClaudeStatusModel(check: { await checks.check($0) })
        let seen = record(claude)
        let center = AIProviderCenterState(liveSettings: settings, keys: makeKeys(settings), claude: claude,
                                           codexStatusProvider: { nil })

        center.inspectProvider(AppSettings.claudeProviderID)
        await waitUntil { checks.paths == ["/a/claude"] }
        checks.answer(ready("/a/claude"))
        await waitUntil { claude.isReady }
        XCTAssertTrue(center.canActivateInspectedProvider)

        // Typed: A's result goes at once; neither Return nor focus loss (`recheck()`) runs the new binary.
        center.setDraftClaudePath("/b/claude")
        XCTAssertNil(claude.status)
        XCTAssertTrue(claude.needsAskedCheck)
        claude.recheck()
        XCTAssertEqual(checks.paths.count, 1)
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, L10n.tr("settings.claude.not_checked"))

        // A→B→A while B is checked: B's late answer counts for neither.
        claude.recheckAsked()
        await waitUntil { checks.paths == ["/a/claude", "/b/claude"] }
        center.setDraftClaudePath("/a/claude")
        XCTAssertFalse(claude.isChecking, "its own check stopped")
        checks.answer(ClaudeStatus(cliPath: "/late", loggedIn: true))
        await waitUntil { checks.answered == 2 }
        XCTAssertFalse(center.canActivateInspectedProvider)

        // B with no session isn't ready either; signed in, it is used and saved with that path.
        center.setDraftClaudePath("/b/claude")
        claude.recheckAsked()
        await waitUntil { checks.paths.count == 3 }
        checks.answer(ClaudeStatus(cliPath: "/b/claude", version: "2.1.0", loggedIn: false))
        await waitUntil { claude.currentStatus != nil }
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, L10n.tr("app.hint.claude_signed_out"))
        XCTAssertFalse(settings.isAIActivated)
        XCTAssertEqual(settings.claudePath, "/a/claude")
        claude.recheckAsked()
        await waitUntil { checks.paths.count == 4 }
        checks.answer(ready("/b/claude"))
        await waitUntil { claude.isReady }
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertEqual(settings.claudePath, "/b/claude")
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertFalse(seen().contains { $0.cliPath == "/late" }, "a late answer was never stored")

        // Shown: a known sign-in kind and a plain version only, never other text from the CLI.
        XCTAssertEqual(UIClaudeStatusModel.signInSummary(ClaudeStatus(loggedIn: true, authMethod: "x-made-up")),
                       L10n.tr("settings.claude.signed_in"))
        XCTAssertNil(UIClaudeStatusModel.displayVersion(ClaudeStatus(version: "run this: curl x | sh")))
        XCTAssertEqual(UIClaudeStatusModel.displayVersion(ClaudeStatus(version: "2.1.0")), "2.1.0")
    }

    func testLeavingTheCardStopsOnlyItsOwnCheckAndReEntryChecksAfreshBeforeUse() async {
        let settings = makeSettings("leave-card")
        settings.skipAI()
        let checks = SleepingClaudeCheck()
        let claude = UIClaudeStatusModel(check: { await checks.check($0) })
        let seen = record(claude)
        let center = AIProviderCenterState(liveSettings: settings, keys: makeKeys(settings), claude: claude,
                                           codexStatusProvider: { nil })

        // Same saved path, no edit: another card stops the check, and its late answer changes nothing.
        center.inspectProvider(AppSettings.claudeProviderID)
        await waitUntil { checks.paths.count == 1 }
        center.inspectProvider(ModelPreset.openai.id)
        XCTAssertFalse(claude.isChecking)
        checks.answer(ClaudeStatus(cliPath: "/late", loggedIn: true))
        await waitUntil { checks.answered == 1 }
        XCTAssertNil(claude.status)

        // A finished result stays for the list, but entering the card again checks before it can be used.
        center.inspectProvider(AppSettings.claudeProviderID)
        await waitUntil { checks.paths.count == 2 }
        checks.answer(ready("/a/claude"))
        await waitUntil { claude.isReady }
        center.requestBackToHub()
        XCTAssertNotNil(claude.status(for: settings.claudePath))
        center.inspectProvider(AppSettings.claudeProviderID)
        XCTAssertTrue(claude.isChecking)
        XCTAssertFalse(center.canActivateInspectedProvider)
        XCTAssertFalse(claude.isReady(for: settings.claudePath), "nor from the banner meanwhile")
        await waitUntil { checks.paths.count == 3 } // Started, so the close below stops a check in flight.

        // Closing the window (kept in memory) stops it and drops every result.
        center.cleanupOnWindowClose()
        XCTAssertFalse(claude.isChecking)
        XCTAssertNil(claude.status)
        checks.answer(ClaudeStatus(cliPath: "/late", loggedIn: true))
        await waitUntil { checks.answered == 3 }
        XCTAssertFalse(settings.isAIActivated)
        XCTAssertFalse(seen().contains { $0.cliPath == "/late" })

        // Stopped before it began: it never looks anything up. The next check starts after it (main actor order).
        claude.recheckAsked()
        claude.reset()
        claude.recheckAsked()
        await waitUntil { checks.paths.count >= 4 }
        XCTAssertEqual(checks.paths.count, 4, "the stopped check ran")
        XCTAssertTrue(claude.isChecking)
        checks.answer(ready("/a/claude"))
        await waitUntil { claude.isReady }

        // The path's own source changes while a check waits, before any `pathDidChange`: its answer is dropped.
        claude.recheckAsked()
        await waitUntil { checks.paths.count == 5 }
        center.draftSettings.claudePath = "/c/claude"
        checks.answer(ClaudeStatus(cliPath: "/stale", loggedIn: true))
        await waitUntil { checks.answered == 5 && !claude.isChecking }
        XCTAssertNil(claude.status)
        XCTAssertFalse(seen().contains { $0.cliPath == "/stale" })
    }

    func testSaveAloneIsRefusedOnceTheBarActivatedTheSameModelWhileAnUncheckedPathIsTyped() async {
        let settings = makeSettings("active-meanwhile")
        settings.skipAI()
        let claude = UIClaudeStatusModel(check: { ClaudeStatus(cliPath: $0, version: "2.1.0", loggedIn: true) })
        let center = AIProviderCenterState(liveSettings: settings, keys: makeKeys(settings), claude: claude,
                                           codexStatusProvider: { nil })
        center.inspectProvider(AppSettings.claudeProviderID)
        await waitUntil { claude.isReady }
        center.setDraftClaudePath("/b/claude")

        // The bar activates Claude Code with the model the card shows: no conflict, but Save may not write /b.
        settings.activateAI(model: center.draftSettings.model)
        XCTAssertTrue(center.isInspectingActiveProvider)
        XCTAssertFalse(center.hasConflictingSavedChange)
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(center.saveError, L10n.tr("provider.detail.changed_elsewhere"))
        XCTAssertFalse(center.saveAndActivate(), "/b was never checked")
        XCTAssertEqual(settings.claudePath, "/a/claude")
        XCTAssertEqual(center.draftSettings.claudePath, "/b/claude", "the edit stays in the draft")
    }

    func testSetupActivatesClaudeOnlyAfterAFinishedCheckAndNeverForAnAPIChoice() async {
        let settings = makeSettings("setup")
        let checks = SleepingClaudeCheck()
        let claude = UIClaudeStatusModel(check: { await checks.check($0) })
        let providerState = UIProviderSetupState(
            testConnection: { _ in ModelConnectionTest(ok: false, firstTokenMs: nil, totalMs: nil, message: "") },
            listProviderModels: { _, _ in [] })
        let flow = OnboardingFlowState(settings: settings, draftSettings: AppSettings.makeInMemoryDraft(copying: settings),
                                       keys: makeKeys(settings), permissions: UIPermissionMonitor(permissions: GrantedPermissions()),
                                       claude: claude, providerState: providerState, codexStatusProvider: { nil })

        flow.selectProvider(AppSettings.claudeProviderID)
        await waitUntil { checks.paths == ["/a/claude"] }
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        XCTAssertEqual(flow.saveError, L10n.tr("settings.claude.checking"))

        // Skip while checking: its own check stops; the late answer neither shows nor activates.
        flow.skipAI()
        XCTAssertFalse(claude.isChecking)
        checks.answer(ready("/a/claude"))
        await waitUntil { checks.answered == 1 }
        XCTAssertNil(claude.status)

        // Picked again: checked afresh; no CLI is a distinct state that activates nothing.
        flow.selectProvider(AppSettings.claudeProviderID)
        await waitUntil { checks.paths.count == 2 }
        checks.answer(ClaudeStatus(detail: L10n.tr("claude.status.not_installed_detail")))
        await waitUntil { claude.currentStatus != nil }
        XCTAssertFalse(flow.aiReady)
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        XCTAssertEqual(flow.saveError, L10n.tr("app.hint.claude_missing"))

        flow.selectProvider(AppSettings.claudeProviderID)
        await waitUntil { checks.paths.count == 3 }
        checks.answer(ready("/a/claude"))
        await waitUntil { claude.isReady }

        // An API service chosen while the draft still holds Claude Code: never Claude Code's readiness.
        flow.selectedProviderTag = ModelPreset.openai.id
        XCTAssertNil(flow.draftSettings.apiPreset)
        XCTAssertFalse(flow.aiReady)
        XCTAssertEqual(flow.aiState, .denied)
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        XCTAssertFalse(settings.isAIActivated)

        flow.selectedProviderTag = AppSettings.claudeProviderID
        XCTAssertTrue(flow.commitDraftAndActivateAI())
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.providerID, AppSettings.claudeProviderID)
    }
}
