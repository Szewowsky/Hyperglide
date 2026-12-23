import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// What VoiceOver says about the hint's button follows the action, not its title. Offscreen, no Keychain.
@MainActor
final class SetupHintActionTests: XCTestCase {
    private let settingsKey = "bar.hint.choose_ai.a11y_hint"
    private var suite = ""
    private var panel: CommandPanelController!
    /// Shared by the whole test process: put back as they were.
    private var previousUsesKeychain = true
    private var previousShared = (selection: InterfaceLanguage.system, language: ResolvedInterfaceLanguage.english)
    private var previousL10n = (selection: InterfaceLanguage.system, language: ResolvedInterfaceLanguage.english)

    override func setUp() async throws {
        previousUsesKeychain = APIKeyStore.shared.usesKeychain
        previousShared = (AppLocalization.shared.selection, AppLocalization.shared.language)
        previousL10n = (L10n.currentSelection, L10n.currentLanguage)
        APIKeyStore.shared.usesKeychain = false
        suite = "app.glide.tests.setup-hint-\(UUID().uuidString)"
        let settings = AppSettings(defaults: InMemoryDefaults(suiteName: suite)!, preferredLanguages: ["en-US"])
        panel = CommandPanelController(settings: settings, offscreen: true)
    }

    override func tearDown() async throws {
        panel = nil
        InMemoryDefaults().removePersistentDomain(forName: suite)
        // The bridge sets both; other tests may have set only `L10n`, so that one goes last.
        // `.system` resolves to the language that was in effect, whatever this Mac prefers.
        AppLocalization.shared.setSelection(previousShared.selection, preferredLanguages: [previousShared.language.rawValue])
        L10n.setSelection(previousL10n.selection, preferredLanguages: [previousL10n.language.rawValue])
        APIKeyStore.shared.usesKeychain = previousUsesKeychain
    }

    private func show(_ repair: APIKeyRepair, action: @escaping () -> Void = {}) {
        panel.setSetupHint("Problem", actionTitle: repair.title, actionHintKey: repair.hintKey, action: action)
    }

    func testTheHintFollowsTheActionAndGoesAwayWithIt() {
        var performed: [String] = []
        show(.retryRead) { performed.append("retry") }
        XCTAssertEqual(panel.model.setupHintActionHintKey, APIKeyRepair.retryRead.hintKey)
        XCTAssertNotEqual(panel.model.setupHintActionHintKey, settingsKey)
        panel.model.onSetupHintAction?()

        show(.enterKey) { performed.append("settings") }
        XCTAssertEqual(panel.model.setupHintActionHintKey, settingsKey)
        panel.model.onSetupHintAction?()
        XCTAssertEqual(performed, ["retry", "settings"])

        show(.retryRead)
        panel.setSetupHint("Only text")
        XCTAssertEqual(panel.model.setupHint, "Only text")
        XCTAssertNil(panel.model.setupHintActionTitle)
        XCTAssertNil(panel.model.setupHintActionHintKey)
        XCTAssertNil(panel.model.onSetupHintAction)

        show(.retryRead)
        panel.setSetupHint(nil)
        XCTAssertNil(panel.model.setupHint)
        XCTAssertNil(panel.model.setupHintActionHintKey)
    }

    func testTheShorterCallStillMeansOpeningTheSettings() {
        show(.retryRead)
        panel.setSetupHint("Choose", actionTitle: "Choose AI", action: {})
        XCTAssertEqual(panel.model.setupHintActionHintKey, settingsKey)
        panel.setSetupHint("Choose", actionTitle: " ", action: {})
        XCTAssertNil(panel.model.setupHintActionHintKey, "no button, no hint")
    }

    /// The model keeps the key, so the shown hint is translated again when the language changes.
    func testBothHintsAreTranslatedLive() {
        show(.retryRead)
        let key = panel.model.setupHintActionHintKey ?? ""
        AppLocalization.shared.setSelection(.english)
        XCTAssertEqual(AppLocalization.shared.tr(key), "Reads the key from the Keychain again")
        XCTAssertEqual(AppLocalization.shared.tr(settingsKey), "Opens AI provider settings")
        AppLocalization.shared.setSelection(.polish)
        XCTAssertEqual(AppLocalization.shared.tr(key), "Ponownie odczytuje klucz z Pęku kluczy")
        XCTAssertEqual(AppLocalization.shared.tr(settingsKey), "Otwiera ustawienia dostawcy AI")
    }
}
