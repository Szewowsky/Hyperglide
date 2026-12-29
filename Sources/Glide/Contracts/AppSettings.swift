import AppKit
import Combine
import CoreGraphics
import GlideCore

/// How quickly the agent glides the pointer before clicking.
enum MouseSpeed: String, CaseIterable, Identifiable {
    case instant, fast, balanced, deliberate

    var id: String { rawValue }

    /// Pointer glide duration before a click/drag.
    var glideDuration: TimeInterval {
        switch self {
        case .instant: return 0
        case .fast: return 0.07
        case .balanced: return 0.18
        case .deliberate: return 0.45
        }
    }

    var displayName: String {
        switch self {
        case .instant: return L10n.tr("mouse_speed.instant")
        case .fast: return L10n.tr("mouse_speed.fast")
        case .balanced: return L10n.tr("mouse_speed.balanced")
        case .deliberate: return L10n.tr("mouse_speed.deliberate")
        }
    }
}

/// The shortcut type before shortcuts became editable. Kept as a name so older code and tests read the same.
typealias HotKeyPreset = HotKeyCombo

/// Model choices offered in the UI. For Claude Code models `id` is passed to `claude --model`; API models
/// use "<preset id>/<model>", split at the first slash ("openrouter/deepseek/deepseek-v4.1-flash" is the
/// model "deepseek/deepseek-v4.1-flash" on OpenRouter).
struct ModelChoice: Identifiable, Hashable {
    let id: String
    let name: String
    let detail: String

    /// Models run by the local Claude Code CLI (your Claude subscription).
    static var claude: [ModelChoice] {
        [
            ModelChoice(id: "haiku", name: L10n.tr("model.claude.haiku.name"), detail: L10n.tr("model.claude.haiku.detail")),
            ModelChoice(id: "sonnet", name: L10n.tr("model.claude.sonnet.name"), detail: L10n.tr("model.claude.sonnet.detail")),
            ModelChoice(id: "opus", name: L10n.tr("model.claude.opus.name"), detail: L10n.tr("model.claude.opus.detail")),
        ]
    }

    /// API models with a friendlier name than their model id.
    private static var friendly: [ModelChoice] {
        [
            ModelChoice(id: "minimax/DeepSeek-Flash", name: "DeepSeek Flash", detail: L10n.tr("model.friendly.minimax_deepseek_flash.detail")),
            ModelChoice(id: "minimax/MiniMax-M3.1-Flash", name: "MiniMax Flash", detail: L10n.tr("model.friendly.minimax_m31_flash.detail")),
            ModelChoice(id: "minimax/MiniMax-M3", name: "MiniMax M3", detail: L10n.tr("model.friendly.minimax_m3.detail")),
        ]
    }

    /// The Codex provider (OpenAI models through the Codex CLI and a ChatGPT sign-in, no API key).
    static let codexPresetID = "codex"

    /// The id of an API model.
    static func apiID(preset: ModelPreset, model: String) -> String { "\(preset.id)/\(model)" }

    static func named(_ id: String) -> ModelChoice {
        if id == AppSettings.unselectedModelID {
            return ModelChoice(id: AppSettings.unselectedModelID,
                               name: L10n.tr("bar.model.choose_ai"),
                               detail: L10n.tr("bar.model.choose_ai.detail"))
        }
        if let known = claude.first(where: { $0.id == id }) ?? friendly.first(where: { $0.id == id }) { return known }
        if let preset = apiPreset(for: id) {
            let model = apiModel(for: id)
            let cost = preset.backend == .openCode
                ? L10n.tr("model.cost.opencode")
                : preset.id == ModelChoice.codexPresetID ? L10n.tr("model.cost.codex")
                : preset.isLocal ? L10n.tr("model.cost.local") : L10n.tr("model.cost.api_key")
            let modelName = model.isEmpty ? L10n.tr("model.none_chosen") : model
            return ModelChoice(id: id, name: shortName(model: model, preset: preset),
                               detail: L10n.format("model.detail.format", modelName, preset.localizedTitle, cost))
        }
        return ModelChoice(id: id, name: id, detail: id)
    }

    /// The text of the model's menu item: "Fastest — Claude Haiku 5.5" for Claude Code, the friendly name
    /// or the full model id for API models (they are listed under their provider).
    var menuTitle: String {
        if ModelChoice.apiPreset(for: id) != nil {
            return ModelChoice.friendly.contains(self) ? name : ModelChoice.apiModel(for: id)
        }
        let model = detail.components(separatedBy: " — ").first ?? detail
        return model == name ? name : "\(name) — \(model)"
    }

    /// The API provider for a model id like "minimax/DeepSeek-Flash"; nil for Claude Code models.
    static func apiPreset(for id: String) -> ModelPreset? {
        guard let slash = id.firstIndex(of: "/") else { return nil }
        guard let preset = ModelPreset.preset(id: String(id[..<slash])), preset.backend != .claudeCode else { return nil }
        return preset
    }

    /// "minimax/DeepSeek-Flash" → "DeepSeek-Flash"; "openrouter/deepseek/deepseek-v4.1-flash" →
    /// "deepseek/deepseek-v4.1-flash".
    static func apiModel(for id: String) -> String {
        guard let slash = id.firstIndex(of: "/") else { return id }
        return String(id[id.index(after: slash)...])
    }

    /// A short label for the command bar's pill: the model id without its vendor folder
    /// ("deepseek/deepseek-v4.1-flash" → "deepseek-v4.1-flash"), at most 24 characters.
    static func shortName(model: String, preset: ModelPreset) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return preset.localizedTitle }
        let last = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        return last.count > 24 ? String(last.prefix(23)) + "…" : last
    }

    /// The model's own name, for the command bar: "Sonnet 5.5" (not "Balanced"), "GPT-6.3 Astra",
    /// "DeepSeek Flash", or the short model id.
    var displayName: String { Self.displayName(for: id) }

    static func displayName(for id: String) -> String {
        if id == AppSettings.unselectedModelID { return L10n.tr("bar.model.choose_ai") }
        if let known = claude.first(where: { $0.id == id }) {
            let model = known.detail.components(separatedBy: " — ").first ?? known.name
            return model.hasPrefix("Claude ") ? String(model.dropFirst("Claude ".count)) : model
        }
        if let friendlyChoice = friendly.first(where: { $0.id == id }) { return friendlyChoice.name }
        if let preset = apiPreset(for: id) {
            let model = apiModel(for: id)
            if let pretty = CodexReasoningCatalog.prettyName(model: model) { return pretty }
            return shortName(model: model, preset: preset)
        }
        return id
    }

    /// The speed / depth hint for Claude Code's models ("Fastest", "Balanced", "Smartest"); nil for the rest.
    var tier: String? { ModelChoice.claude.contains(self) ? name : nil }

    /// Up to `limit` suggested models of a provider, followed by `extra` ids not already listed.
    static func choices(for preset: ModelPreset, limit: Int = 5, including extra: [String] = []) -> [ModelChoice] {
        var ids = preset.models.prefix(limit).map { apiID(preset: preset, model: $0) }
        for id in extra where !ids.contains(id) && apiPreset(for: id)?.id == preset.id && !apiModel(for: id).isEmpty {
            ids.append(id)
        }
        return ids.map { named($0) }
    }
}

/// A titled group of models in the command bar's menu: Claude Code, then each provider on the list of connections.
struct ModelMenuSection: Identifiable, Equatable {
    let id: String
    /// The provider's name, with "Used earlier, unchecked" for one only remembered from 0.5.1.
    let title: String
    let choices: [ModelChoice]
    /// Why the provider is listed (`AppSettings.connectionEvidence`).
    var evidence: ProviderEvidence? = nil
}

/// A reasoning level ("low", "xhigh", …) as the command bar and Settings show it.
enum ReasoningEffortLevel {
    static func label(_ level: String) -> String {
        switch level {
        case "low": return L10n.tr("effort.level.low")
        case "medium": return L10n.tr("effort.level.medium")
        case "high": return L10n.tr("effort.level.high")
        case "xhigh": return L10n.tr("effort.level.xhigh")
        case "max": return L10n.tr("effort.level.max")
        case "ultra": return L10n.tr("effort.level.ultra")
        case "persistent": return L10n.tr("effort.level.persistent")
        default: return level.prefix(1).uppercased() + level.dropFirst()
        }
    }

    /// One sentence about the level (the Codex catalog's wording for its levels).
    static func detail(_ level: String) -> String {
        switch level {
        case "low": return L10n.tr("effort.detail.low")
        case "medium": return L10n.tr("effort.detail.medium")
        case "high": return L10n.tr("effort.detail.high")
        case "xhigh": return L10n.tr("effort.detail.xhigh")
        case "max": return L10n.tr("effort.detail.max")
        case "ultra": return L10n.tr("effort.detail.ultra")
        case "persistent": return L10n.tr("effort.detail.persistent")
        default: return label(level)
        }
    }

    /// An SF Symbol that grows with the level.
    static func symbol(_ level: String) -> String {
        switch level {
        case "low": return "gauge.with.dots.needle.33percent"
        case "medium": return "gauge.with.dots.needle.50percent"
        case "high": return "gauge.with.dots.needle.67percent"
        case "xhigh", "max": return "gauge.with.dots.needle.100percent"
        case "ultra": return "sparkles"
        case "persistent": return "infinity"
        default: return "gauge.with.dots.needle.50percent"
        }
    }
}

/// The reasoning levels each Codex model takes, copied from the Codex CLI's local model catalog
/// (`supported_reasoning_levels` in ~/.codex/models_cache.json, listed models only). A model that isn't
/// here gets no level picker and keeps the preset's "low": Glide never offers a level a model may refuse.
enum CodexReasoningCatalog {
    /// Codex's level when the user hasn't picked one for the model.
    static let defaultLevel = "low"

    private static let five = ["low", "medium", "high", "xhigh", "max"]
    private static let six = five + ["ultra"]

    static let levelsByModel: [String: [String]] = [
        "gpt-6.3-astra": six + ["persistent"],
        "gpt-6.2-astra": six,
        "gpt-6.2-sol": six,
        "gpt-6.1-terra": six,
        "gpt-6.1-sol": six,
        "gpt-6-astra": six,
        "gpt-6-sol": six,
        "gpt-6-luna": five,
        "gpt-5.6-sol": six,
        "gpt-5.6-terra": six,
        "gpt-5.6-luna": five,
    ]

    /// The levels `model` takes, lowest first; empty when the catalog doesn't know the model.
    static func levels(for model: String) -> [String] {
        levelsByModel[model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? []
    }

    /// "gpt-6.3-astra" → "GPT-6.3 Astra", "gpt-5.4-mini" → "GPT-5.4 Mini"; nil for other names.
    static func prettyName(model: String) -> String? {
        let parts = model.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-").map(String.init)
        guard parts.count >= 2, parts[0].lowercased() == "gpt", parts[1].first?.isNumber == true else { return nil }
        let rest = parts.dropFirst(2).map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return (["GPT-" + parts[1]] + rest).joined(separator: " ")
    }
}

/// Whether screenshots go to an API model. Automatic sends them unless the preset lists the model as
/// text-only; either way Glide falls back to the element list if the model rejects an image.
enum ProviderImageMode: String, CaseIterable, Identifiable {
    case automatic, always, never

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: return L10n.tr("image_mode.automatic")
        case .always: return L10n.tr("image_mode.on")
        case .never: return L10n.tr("image_mode.off")
        }
    }
}

/// Whether AI has been explicitly activated, explicitly skipped for local-only use, or not chosen yet.
enum AIActivationState: String, Equatable, Sendable {
    case unconfigured
    case skipped
    case activated
}

/// Whether the user agreed that their voice may go to Apple Speech, a recipient that can send audio off this Mac (R6).
/// Only an explicit choice counts: the microphone or Speech Recognition permission, the speech engine, the language and
/// AI activation never imply it.
enum AppleSpeechConsent: String, Sendable, Equatable {
    case undecided, granted, denied
}

/// User preferences, persisted in UserDefaults. Read and written on the main actor.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings(defaults: TrackedSettingsDefaults.live)
    /// Model ID shown by the command bar when AI has not been activated yet.
    nonisolated static let unselectedModelID = ""

    private let defaults: UserDefaults?
    private let preferredLanguages: [String]
    /// Writes a privacy marker BEFORE writing `defaults` when tightening one of the six privacy settings, and clears it
    /// on a conscious change back. Nil for in-memory drafts (`defaults == nil`) and isolated tests.
    weak var privacyMarkerHandler: PrivacyMarkerHandling?

    @Published var model: String {
        didSet {
            defaults?.set(model, forKey: Keys.model)
            markAnthropic55To56MigrationDoneIfLegacyChoice(modelID: model)
            rememberModel(model)
        }
    }
    /// In-memory-only model currently executing agent tasks when a rate-limited provider is temporarily
    /// substituted by a successor. Never persisted to UserDefaults and never mutates `model`.
    @Published private(set) var activeAgentModelOverride: String?
    /// Whether AI is active, explicitly skipped, or awaiting initial choice.
    @Published private(set) var aiActivationState: AIActivationState {
        didSet {
            defaults?.set(aiActivationState.rawValue, forKey: ActivationKeys.aiActivationState)
            defaults?.set(true, forKey: ActivationKeys.aiMigrationDone)
        }
    }
    /// What Hyperglide does when Claude or Codex hits its plan limit (`.ask` by default, never `.auto` without user action).
    @Published var handoverMode: HandoverMode {
        willSet {
            guard defaults != nil, newValue != handoverMode, newValue != .auto else { return }
            privacyMarkerHandler?.recordPrivacyTightening(.handoverMode(newValue))
        }
        didSet {
            defaults?.set(handoverMode.rawValue, forKey: HandoverKeys.mode)
            if handoverMode == .auto, oldValue != .auto {
                handoverAddressChangedNotices.removeAll()
                handoverDemotedOnLoad.removeAll()
                approveCurrentAutoAddresses()
                if defaults != nil {
                    privacyMarkerHandler?.clearPrivacyTightening(.handoverMode(.auto))
                }
            } else if handoverMode == .stop {
                handoverAddressChangedNotices.removeAll()
                handoverDemotedOnLoad.removeAll()
            }
            if handoverMode != oldValue {
                onHandoverSettingsChanged()
            }
        }
    }
    /// Limited providers whose `.auto` mode was demoted to `.ask` due to a destination address change,
    /// kept so Settings explains why `.ask` is selected until the user re-selects a mode or successor.
    @Published private(set) var handoverAddressChangedNotices: Set<String> = []
    /// Limited providers whose imported/saved `.auto` lacked a matching destination binding at launch.
    private var handoverDemotedOnLoad: Set<String> = []
    /// Configured successor provider id when Claude hits its plan limit (`""` = none chosen).
    @Published var handoverClaudeSuccessor: String {
        didSet {
            defaults?.set(handoverClaudeSuccessor, forKey: HandoverKeys.claudeSuccessor)
            guard !suppressHandoverChangeCallback else { return }
            if handoverMode == .auto, handoverClaudeSuccessor != oldValue {
                recordAutoAddressBinding(for: .claude)
            }
            if handoverClaudeSuccessor != oldValue {
                onHandoverSettingsChanged()
            }
        }
    }
    /// Configured successor provider id when Codex hits its plan limit (`""` = none chosen).
    @Published var handoverCodexSuccessor: String {
        didSet {
            defaults?.set(handoverCodexSuccessor, forKey: HandoverKeys.codexSuccessor)
            guard !suppressHandoverChangeCallback else { return }
            if handoverMode == .auto, handoverCodexSuccessor != oldValue {
                recordAutoAddressBinding(for: .codex)
            }
            if handoverCodexSuccessor != oldValue {
                onHandoverSettingsChanged()
            }
        }
    }
    /// Configured successor model id when Claude hits its plan limit (`""` = provider's last used model).
    @Published var handoverClaudeSuccessorModel: String {
        didSet {
            defaults?.set(handoverClaudeSuccessorModel, forKey: HandoverKeys.claudeSuccessorModel)
            if !suppressHandoverChangeCallback, handoverClaudeSuccessorModel != oldValue {
                onHandoverSettingsChanged()
            }
        }
    }
    /// Configured successor model id when Codex hits its plan limit (`""` = provider's last used model).
    @Published var handoverCodexSuccessorModel: String {
        didSet {
            defaults?.set(handoverCodexSuccessorModel, forKey: HandoverKeys.codexSuccessorModel)
            if !suppressHandoverChangeCallback, handoverCodexSuccessorModel != oldValue {
                onHandoverSettingsChanged()
            }
        }
    }
    /// Batches provider+model updates in `setHandoverSuccessor` so `onHandoverSettingsChanged` fires once with both updated.
    private var suppressHandoverChangeCallback = false
    /// Saved destination bindings ("providerID|normalizedURL") approved when `.auto` was turned on or a successor was
    /// picked while in `.auto`. Missing or mismatched binding demotes `.auto` back to `.ask`.
    @Published private(set) var handoverAutoApprovedAddresses: [String: String] {
        didSet {
            defaults?.set(handoverAutoApprovedAddresses, forKey: HandoverKeys.autoApprovedAddresses)
        }
    }
    /// Called after handover mode or successor changes so the controller refreshes `.auto` identity baselines.
    var onHandoverSettingsChanged: @MainActor () -> Void = {}
    /// Base URL per provider id, for presets that allow one (Ollama, LM Studio, custom endpoints).
    /// Missing or empty = the preset's own URL.
    @Published var providerBaseURLs: [String: String] { didSet { defaults?.set(providerBaseURLs, forKey: Keys.baseURLs) } }
    /// Screenshot sending per provider id (`ProviderImageMode` raw values); missing = automatic.
    @Published var providerImageModes: [String: String] {
        willSet {
            guard defaults != nil else { return }
            let never = ProviderImageMode.never.rawValue
            for (provider, mode) in newValue where mode == never && providerImageModes[provider] != never {
                privacyMarkerHandler?.recordPrivacyTightening(.providerScreenshots(provider: provider))
            }
        }
        didSet {
            defaults?.set(providerImageModes, forKey: Keys.imageModes)
            guard defaults != nil else { return }
            let never = ProviderImageMode.never.rawValue
            for (provider, oldMode) in oldValue where oldMode == never && providerImageModes[provider] != never {
                privacyMarkerHandler?.clearPrivacyTightening(.providerScreenshots(provider: provider))
            }
        }
    }
    /// The last model used with each provider, so switching providers back and forth keeps the choice.
    /// "claude" holds the last Claude Code model.
    @Published private(set) var providerModels: [String: String] {
        didSet {
            // The first change after the list of connections started keeps the providers remembered before it
            // (`previouslyUsedProviders`): a model recorded later, by browsing or by a draft, is no evidence.
            if defaults?.object(forKey: ProviderListKeys.usedBefore) == nil {
                defaults?.set(oldValue.keys.sorted(), forKey: ProviderListKeys.usedBefore)
            }
            defaults?.set(providerModels, forKey: Keys.providerModels)
        }
    }
    /// Providers hidden from the list of connections and both bars' model menus. Never the active one: activating
    /// or saving a provider shows it again. Hiding keeps its key, address, models and session; the full catalog
    /// still offers it.
    @Published private(set) var hiddenProviders: Set<String> {
        didSet { defaults?.set(hiddenProviders.sorted(), forKey: ProviderListKeys.hidden) }
    }
    /// Providers the user saved or activated (`markProviderSaved`), not only looked at.
    @Published private(set) var savedProviders: Set<String> {
        didSet { defaults?.set(savedProviders.sorted(), forKey: ProviderListKeys.saved) }
    }
    /// Providers with a model remembered before the list of connections started (0.5.1): used earlier, unchecked.
    /// Fixed once read: what `providerModels` records afterwards doesn't add to it.
    let previouslyUsedProviders: Set<String>
    /// Whether a provider's CLI (`claude`, `codex`, `opencode`) is installed, judged by files only, never by running
    /// a command. Only the app's own preferences (`UserDefaults.standard`) look at this Mac; other settings (tests,
    /// drafts, snapshots) find nothing until given a check of their own.
    var cliInstallCheck: @MainActor (String) -> Bool
    /// Claude Code's `--effort` (all Claude models share it).
    @Published var effort: String { didSet { defaults?.set(effort, forKey: Keys.effort) } }
    /// The reasoning level picked for each Codex model (model id → level); missing = `CodexReasoningCatalog.defaultLevel`.
    @Published private(set) var codexEfforts: [String: String] { didSet { defaults?.set(codexEfforts, forKey: Keys.codexEfforts) } }
    @Published var mouseSpeed: MouseSpeed { didSet { defaults?.set(mouseSpeed.rawValue, forKey: Keys.mouseSpeed) } }
    @Published var screenshotPolicy: ScreenshotPolicy {
        willSet {
            if defaults != nil, newValue == .never, screenshotPolicy != .never {
                privacyMarkerHandler?.recordPrivacyTightening(.screenshotPolicy)
            }
        }
        didSet {
            defaults?.set(screenshotPolicy.rawValue, forKey: Keys.screenshotPolicy)
            if defaults != nil, oldValue == .never, screenshotPolicy != .never {
                privacyMarkerHandler?.clearPrivacyTightening(.screenshotPolicy)
            }
        }
    }
    /// The apps kept out of every picture (`ScreenshotRules`). One that couldn't be read stays so until the user confirms it.
    @Published var appsWithoutScreenshots: AppsWithoutScreenshots {
        willSet {
            guard defaults != nil else { return }
            for id in newValue.names.keys.sorted() where !appsWithoutScreenshots.contains(id) {
                privacyMarkerHandler?.recordPrivacyTightening(.appWithoutScreenshots(id: id))
            }
        }
        didSet {
            defaults?.set(appsWithoutScreenshots.saved, forKey: ScreenshotAppsKeys.names)
            guard defaults != nil else { return }
            for id in oldValue.names.keys.sorted() where !appsWithoutScreenshots.contains(id) {
                privacyMarkerHandler?.clearPrivacyTightening(.appWithoutScreenshots(id: id))
            }
            if oldValue.isUnreadable, !appsWithoutScreenshots.isUnreadable {
                privacyMarkerHandler?.clearPrivacyTightening(.appWithoutScreenshots(id: ""))
            }
        }
    }
    /// Canvas / screenshot width in pixels (1024, 1280 or 1568).
    @Published var screenshotWidth: Int { didSet { defaults?.set(screenshotWidth, forKey: Keys.screenshotWidth) } }
    @Published var maxStepsPerTask: Int { didSet { defaults?.set(maxStepsPerTask, forKey: Keys.maxSteps) } }
    @Published var customInstructions: String { didSet { defaults?.set(customInstructions, forKey: Keys.custom) } }
    /// Override for the `claude` binary path; empty = auto-detect.
    @Published var claudePath: String { didSet { defaults?.set(claudePath, forKey: Keys.claudePath) } }
    /// BCP-47 locale for speech recognition; empty = system language.
    @Published var voiceLocale: String { didSet { defaults?.set(voiceLocale, forKey: Keys.voiceLocale) } }
    /// Preferred input microphone UID; empty = macOS system default (never modifies global system settings).
    @Published var voiceInputDeviceUID: String { didSet { defaults?.set(voiceInputDeviceUID, forKey: Keys.voiceInputDeviceUID) } }
    /// Last known display name of the selected input microphone, shown if the device is disconnected.
    @Published var voiceInputDeviceName: String { didSet { defaults?.set(voiceInputDeviceName, forKey: Keys.voiceInputDeviceName) } }
    /// Hold the global shortcut to talk and release to send; short press still opens text.
    @Published var pushToTalk: Bool { didSet { defaults?.set(pushToTalk, forKey: Keys.pushToTalk) } }
    @Published var hybridBar: Bool { didSet { defaults?.set(hybridBar, forKey: Keys.hybridBar) } }
    /// What ends an utterance in a conversation. It has a key of its own, so a pause saved earlier stays as it was and
    /// is back as soon as the user picks `.fixed`.
    @Published var voiceCommitMode: VoiceCommitMode { didSet { defaults?.set(voiceCommitMode.rawValue, forKey: Keys.voiceCommitMode) } }
    /// Seconds without new words after which spoken words are sent as an instruction. With `.auto` only the upper
    /// bound, for when the microphone can't tell that it is quiet.
    @Published var voiceCommitPause: Double { didSet { defaults?.set(voiceCommitPause, forKey: Keys.voicePause) } }
    /// The speech engine is independent of the model that receives the instruction.
    @Published var voiceAccuracy: VoiceAccuracy {
        willSet {
            if defaults != nil, newValue != .appleOnly, localPushToTalkWasChosen, localPushToTalk {
                privacyMarkerHandler?.recordPrivacyTightening(.localSpeech(engine: newValue.rawValue))
            }
        }
        didSet {
            defaults?.set(voiceAccuracy.rawValue, forKey: Keys.voiceAccuracy)
            if defaults != nil, voiceAccuracy == .appleOnly {
                privacyMarkerHandler?.clearPrivacyTightening(.localSpeech(engine: nil))
            }
        }
    }
    /// A held shortcut uses the on-device model alone: no Apple Speech, no live words. On unless the user said
    /// otherwise (see `localPushToTalkWasChosen`). Apple Speech, as the fallback for a model that isn't ready or as the
    /// chosen engine, is a recipient of the voice: it needs `appleSpeechConsent`, never this setting (R6).
    @Published var localPushToTalk: Bool {
        willSet {
            if defaults != nil, newValue, (!localPushToTalkWasChosen || !localPushToTalk) {
                let engine = voiceAccuracy == .appleOnly ? nil : voiceAccuracy.rawValue
                privacyMarkerHandler?.recordPrivacyTightening(.localSpeech(engine: engine))
            }
        }
        didSet {
            defaults?.set(localPushToTalk, forKey: Keys.localPushToTalk)
            // Never compared first: the privacy marker already answers reads of the engine before it is saved.
            if localPushToTalk, voiceAccuracy != .appleOnly {
                defaults?.set(voiceAccuracy.rawValue, forKey: Keys.voiceAccuracy)
            }
            localPushToTalkWasChosen = true
            if defaults != nil, !localPushToTalk {
                privacyMarkerHandler?.clearPrivacyTightening(.localSpeech(engine: nil))
            }
        }
    }
    /// The user set `localPushToTalk` themselves. Having chosen "bez Apple", they are never handed to Apple.
    private(set) var localPushToTalkWasChosen: Bool
    /// The user's answer for Apple Speech as a recipient of their voice (R6). Only an exact saved "granted" grants;
    /// a missing, unreadable or unknown value is `.undecided`. Changed only through `setAppleSpeechConsent`.
    @Published private(set) var appleSpeechConsent: AppleSpeechConsent
    @Published var commandAliases: [CommandAlias] {
        didSet {
            if let data = try? JSONEncoder().encode(commandAliases) { defaults?.set(data, forKey: Keys.commandAliases) }
        }
    }
    /// Built-in commands the user turned off, each with all its phrasings (`CommandFamily`). Never holds one that can't be
    /// turned off. Changed only through `setDisabledCommands`; Settings goes through `disableCommand` and `enableCommand`.
    @Published private(set) var disabledCommands: Set<CommandFamily> {
        didSet { defaults?.set(disabledCommands.map(\.rawValue).sorted(), forKey: CommandKeys.disabled) }
    }
    @Published var speakReplies: Bool { didSet { defaults?.set(speakReplies, forKey: Keys.speak) } }
    /// Opens Glide; held, push-to-talk. Change it through `ShortcutCenter` so a taken shortcut is never saved.
    @Published var hotKey: HotKeyCombo { didSet { defaults?.set(hotKey.storageString, forKey: Keys.hotKey) } }
    /// Starts and ends a conversation from any app; nil = switched off. Change it through `ShortcutCenter`.
    @Published var conversationHotKey: HotKeyCombo? {
        didSet { defaults?.set(conversationHotKey?.storageString ?? "", forKey: Keys.conversationHotKey) }
    }
    /// Held: records a short screen + system-sound clip for GPT-6.3 Astra; nil = switched off.
    @Published var astraClipHotKey: HotKeyCombo? {
        didSet { defaults?.set(astraClipHotKey?.storageString ?? "", forKey: Keys.astraClipHotKey) }
    }
    /// The user agreed that held clips (screen frames and system sound) are sent to OpenAI. Off by default.
    @Published var astraClipConsent: Bool {
        willSet {
            if defaults != nil, !newValue, astraClipConsent {
                privacyMarkerHandler?.recordPrivacyTightening(.astraClipConsent)
            }
        }
        didSet {
            defaults?.set(astraClipConsent, forKey: Keys.astraClipConsent)
            if defaults != nil, astraClipConsent, !oldValue {
                privacyMarkerHandler?.clearPrivacyTightening(.astraClipConsent)
            }
        }
    }
    /// Consents given to agents connected over MCP don't count until the user gives one again. Only `MCPAccess` changes it:
    /// on for the time of every save, and for good when the save didn't work or the saved consents can't be confirmed.
    private(set) var mcpAccessBlocked: Bool
    /// Skip the eight-second expiry. Manual movement is an independent setting.
    @Published var keepAnnotations: Bool { didSet { defaults?.set(keepAnnotations, forKey: Keys.keepAnnotations) } }
    @Published var dismissOnMouseMove: Bool { didSet { defaults?.set(dismissOnMouseMove, forKey: Keys.dismissOnMouseMove) } }
    /// Colors, on-screen marks and the orb. Only the look: how long marks stay is set above.
    @Published var appearance: AppearanceStyle {
        didSet {
            guard appearance != oldValue else { return }
            // Never nil: a checked key is never removed (`ControlledSettings`).
            if let data = try? JSONEncoder().encode(appearance) { defaults?.set(data, forKey: Keys.appearance) }
        }
    }
    /// Pause the agent while the user moves the mouse or types.
    @Published var pauseOnUserInput: Bool { didSet { defaults?.set(pauseOnUserInput, forKey: Keys.pauseOnInput) } }
    /// Simple requests ("open Safari", "new tab") run at once, without a model turn.
    @Published var instantCommands: Bool { didSet { defaults?.set(instantCommands, forKey: Keys.instantCommands) } }
    /// “Model rozpoznaje komendy, których nie znam”: a request for the Shelf that the grammar doesn't know goes to the
    /// active model with a list of the entries (spec 2026-12-22, D1 and D2). Off: that list is never sent. On by default.
    @Published var modelInterpretsCommands: Bool {
        willSet {
            if defaults != nil, !newValue, modelInterpretsCommands {
                privacyMarkerHandler?.recordPrivacyTightening(.modelInterpretsCommands)
            }
        }
        didSet {
            defaults?.set(modelInterpretsCommands, forKey: InterpretationKeys.enabled)
            if defaults != nil, modelInterpretsCommands, !oldValue {
                privacyMarkerHandler?.clearPrivacyTightening(.modelInterpretsCommands)
            }
        }
    }
    /// Ask GitHub once a day whether there is a newer Hyperglide. Off: only "Check now" in Settings asks. On by default.
    @Published var checksForUpdates: Bool { didSet { defaults?.set(checksForUpdates, forKey: UpdateKeys.checks) } }
    /// The user was told, once, that captions of screenshots may go to the model. Nothing is sent before that.
    private(set) var hasSeenInterpretationNotice: Bool
    /// Ask for confirmation before every external change (clicks, typing, shortcuts, app/file actions),
    /// not only risky ones (issue 11, story 17). Saved per profile; off by default.
    @Published var confirmEveryChange: Bool {
        willSet {
            if defaults != nil, newValue, !confirmEveryChange {
                privacyMarkerHandler?.recordPrivacyTightening(.confirmEveryChange)
            }
        }
        didSet {
            defaults?.set(confirmEveryChange, forKey: ConfirmationKeys.confirmEveryChange)
            if defaults != nil, !confirmEveryChange, oldValue {
                privacyMarkerHandler?.clearPrivacyTightening(.confirmEveryChange)
            }
        }
    }
    @Published var hasCompletedOnboarding: Bool {
        didSet {
            // Never write `false`: the legacy workMode migration interprets explicit `false` as an interrupted 0.5.1 profile
            // and would turn on confirm-every-change.
            guard hasCompletedOnboarding else { return }
            defaults?.set(true, forKey: Keys.onboarded)
        }
    }
    /// How onboarding finished (`.none`, `.completed`, `.skipped`). Never removed from preferences.
    @Published private(set) var onboardingOutcome: OnboardingOutcome {
        didSet {
            defaults?.set(onboardingOutcome.rawValue, forKey: OnboardingKeys.outcome)
        }
    }
    /// Saved resume step while onboarding is unfinished; `""` once completed or skipped. Never removed.
    @Published private(set) var onboardingStep: OnboardingPage? {
        didSet {
            defaults?.set(onboardingStep?.storageKey ?? "", forKey: OnboardingKeys.currentStep)
        }
    }
    /// Non-secret draft AI provider chosen in step 3 before connecting. Never activates AI and never stores API keys.
    @Published private(set) var onboardingAIDraftProvider: String {
        didSet {
            defaults?.set(onboardingAIDraftProvider, forKey: OnboardingKeys.aiDraftProvider)
        }
    }
    /// True after upgrading an existing profile with unfinished onboarding until the user starts or finishes the wizard.
    @Published private(set) var onboardingUpdatedIncomplete: Bool {
        didSet {
            defaults?.set(onboardingUpdatedIncomplete, forKey: OnboardingKeys.updatedIncomplete)
        }
    }
    /// Version stamp recorded on the previous launch; used to recognize the first start after an update.
    @Published private(set) var lastLaunchedAppVersion: String {
        didSet {
            defaults?.set(lastLaunchedAppVersion, forKey: OnboardingKeys.lastLaunchedVersion)
        }
    }
    /// True after the user clicked "Reopen Hyperglide" from step 4 so the next launch knows a relaunch was tried.
    /// Controlled key: never removed, reset to `false` once granted or onboarding finishes.
    @Published private(set) var onboardingScreenRelaunchAttempted: Bool {
        didSet {
            defaults?.set(onboardingScreenRelaunchAttempted, forKey: OnboardingKeys.screenRelaunchAttempted)
        }
    }
    /// Local calendar day ("yyyy-MM-dd") on which the user chose "Not now" for Screen Recording reminders, or `""`.
    /// Controlled key: never removed.
    @Published private(set) var permissionSnoozedDayScreen: String {
        didSet {
            defaults?.set(permissionSnoozedDayScreen, forKey: PermissionReminderKeys.snoozedDayScreen)
        }
    }
    /// Local calendar day ("yyyy-MM-dd") on which the user chose "Not now" for Accessibility reminders, or `""`.
    /// Controlled key: never removed.
    @Published private(set) var permissionSnoozedDayClicking: String {
        didSet {
            defaults?.set(permissionSnoozedDayClicking, forKey: PermissionReminderKeys.snoozedDayClicking)
        }
    }
    /// Local calendar day stamps ("yyyy-MM-dd") keyed by app name for per-app Accessibility denial "Not now" snoozes.
    /// Kept separate from overall Accessibility so snoozing one app never silences general clicking reminders.
    /// Controlled key: never removed.
    @Published private(set) var permissionSnoozedDayAppControl: [String: String] {
        didSet {
            defaults?.set(permissionSnoozedDayAppControl, forKey: PermissionReminderKeys.snoozedDayAppControl)
        }
    }
    /// Whether `defaults` already held non-fresh Hyperglide settings at `init` time (before migrations or edits).
    let hasExistingProfileAtInit: Bool
    @Published var interfaceLanguage: InterfaceLanguage {
        didSet {
            guard let defaults else { return }
            defaults.set(interfaceLanguage.rawValue, forKey: Keys.interfaceLanguage)
            AppLocalization.shared.setSelection(interfaceLanguage, preferredLanguages: preferredLanguages)
        }
    }

    var resolvedInterfaceLanguage: ResolvedInterfaceLanguage {
        interfaceLanguage.resolved(preferredLanguages: preferredLanguages)
    }

    init(defaults: UserDefaults? = .standard, preferredLanguages: [String] = Locale.preferredLanguages) {
        self.defaults = defaults
        self.preferredLanguages = preferredLanguages
        self.hasExistingProfileAtInit = defaults.map(Self.detectExistingProfile(defaults:)) ?? false
        if let defaults {
            Self.migrateAnthropicModels55To56IfNeeded(defaults: defaults)
        }
        model = defaults?.string(forKey: Keys.model) ?? "sonnet"
        providerBaseURLs = defaults?.dictionary(forKey: Keys.baseURLs) as? [String: String] ?? [:]
        providerImageModes = defaults?.dictionary(forKey: Keys.imageModes) as? [String: String] ?? [:]
        let remembered = defaults?.dictionary(forKey: Keys.providerModels) as? [String: String] ?? [:]
        providerModels = remembered
        previouslyUsedProviders = Set(defaults?.stringArray(forKey: ProviderListKeys.usedBefore) ?? Array(remembered.keys))
        hiddenProviders = Set(defaults?.stringArray(forKey: ProviderListKeys.hidden) ?? [])
        savedProviders = Set(defaults?.stringArray(forKey: ProviderListKeys.saved) ?? [])
        cliInstallCheck = (defaults === UserDefaults.standard || defaults === TrackedSettingsDefaults.live) ? { AppSettings.cliLooksInstalled($0) } : { _ in false }
        effort = defaults?.string(forKey: Keys.effort) ?? "low"
        codexEfforts = defaults?.dictionary(forKey: Keys.codexEfforts) as? [String: String] ?? [:]
        mouseSpeed = MouseSpeed(rawValue: defaults?.string(forKey: Keys.mouseSpeed) ?? "") ?? .fast
        screenshotPolicy = ScreenshotPolicy(rawValue: defaults?.string(forKey: Keys.screenshotPolicy) ?? "") ?? .auto
        appsWithoutScreenshots = AppsWithoutScreenshots(saved: defaults?.object(forKey: ScreenshotAppsKeys.names))
        let width = defaults?.integer(forKey: Keys.screenshotWidth) ?? 0
        screenshotWidth = [1024, 1280, 1568].contains(width) ? width : 1280
        let steps = defaults?.integer(forKey: Keys.maxSteps) ?? 0
        maxStepsPerTask = steps > 0 ? steps : 80
        customInstructions = defaults?.string(forKey: Keys.custom) ?? ""
        claudePath = defaults?.string(forKey: Keys.claudePath) ?? ""
        voiceLocale = defaults?.string(forKey: Keys.voiceLocale) ?? ""
        voiceInputDeviceUID = defaults?.string(forKey: Keys.voiceInputDeviceUID) ?? ""
        voiceInputDeviceName = defaults?.string(forKey: Keys.voiceInputDeviceName) ?? ""
        pushToTalk = defaults?.object(forKey: Keys.pushToTalk) as? Bool ?? true
        hybridBar = defaults?.object(forKey: Keys.hybridBar) as? Bool ?? true
        voiceCommitMode = VoiceCommitMode(rawValue: defaults?.string(forKey: Keys.voiceCommitMode) ?? "") ?? .fixed
        let pause = defaults?.double(forKey: Keys.voicePause) ?? 0
        voiceCommitPause = pause > 0 ? pause : 0.7
        voiceAccuracy = VoiceAccuracy(rawValue: defaults?.string(forKey: Keys.voiceAccuracy) ?? "") ?? .parakeetV3
        localPushToTalkWasChosen = defaults?.object(forKey: Keys.localPushToTalk) != nil
        localPushToTalk = localPushToTalkWasChosen ? (defaults?.bool(forKey: Keys.localPushToTalk) ?? true) : true
        // Read without writing. A string only: a number or a flag saved under the key is no answer.
        appleSpeechConsent = (defaults?.object(forKey: SpeechConsentKeys.appleSpeech) as? String)
            .flatMap(AppleSpeechConsent.init(rawValue:)) ?? .undecided
        // Two saved phrases with one id (edited or damaged preferences) would pass for one in every check that leaves
        // "the phrase itself" out. Each later one gets its own id here, in memory: nothing is lost and nothing is written.
        var seenAliasIDs = Set<UUID>()
        commandAliases = (defaults?.data(forKey: Keys.commandAliases)
            .flatMap { try? JSONDecoder().decode([CommandAlias].self, from: $0) } ?? []).map { alias in
                guard !seenAliasIDs.insert(alias.id).inserted else { return alias }
                var copy = alias
                repeat { copy.id = UUID() } while !seenAliasIDs.insert(copy.id).inserted
                return copy
            }
        // Nothing saved (an older version): every command is on. A name this version doesn't know is left out.
        disabledCommands = Set((defaults?.stringArray(forKey: CommandKeys.disabled) ?? [])
            .compactMap(CommandFamily.init(rawValue:)).filter(\.canBeDisabled))
        speakReplies = defaults?.bool(forKey: Keys.speak) ?? false
        /// A shortcut that can be off: "" = off, nothing saved (or not readable) = its default.
        func optionalHotKey(_ key: String, default preset: HotKeyCombo) -> HotKeyCombo? {
            guard let saved = defaults?.string(forKey: key) else { return preset }
            return saved.isEmpty ? nil : (HotKeyCombo(storageString: saved) ?? preset)
        }
        let glide = HotKeyCombo(storageString: defaults?.string(forKey: Keys.hotKey) ?? "") ?? .controlOptionSpace
        let clip = optionalHotKey(Keys.astraClipHotKey, default: .controlOptionV)
        let conversation = optionalHotKey(Keys.conversationHotKey, default: .controlOptionD)
        hotKey = glide
        astraClipHotKey = clip
        // Someone may have picked ⌃⌥D for another shortcut before this one existed: theirs keeps working.
        conversationHotKey = conversation == glide || conversation == clip ? nil : conversation
        astraClipConsent = defaults?.bool(forKey: Keys.astraClipConsent) ?? false
        mcpAccessBlocked = defaults?.bool(forKey: MCPKeys.blocked) ?? false
        keepAnnotations = defaults?.bool(forKey: Keys.keepAnnotations) ?? false
        dismissOnMouseMove = defaults?.object(forKey: Keys.dismissOnMouseMove) as? Bool ?? true
        appearance = defaults?.data(forKey: Keys.appearance)
            .flatMap { try? JSONDecoder().decode(AppearanceStyle.self, from: $0) } ?? AppearanceStyle()
        pauseOnUserInput = defaults?.object(forKey: Keys.pauseOnInput) as? Bool ?? true
        instantCommands = defaults?.object(forKey: Keys.instantCommands) as? Bool ?? true
        modelInterpretsCommands = defaults?.object(forKey: InterpretationKeys.enabled) as? Bool ?? true
        checksForUpdates = defaults?.object(forKey: UpdateKeys.checks) as? Bool ?? true
        hasSeenInterpretationNotice = defaults?.bool(forKey: InterpretationKeys.noticeSeen) ?? false
        confirmEveryChange = defaults.map(Self.migrateLegacyWorkModeIfNeeded(defaults:)) ?? false
        let storedOutcome = (defaults?.string(forKey: OnboardingKeys.outcome))
            .flatMap(OnboardingOutcome.init(rawValue:)) ?? .none
        onboardingOutcome = storedOutcome
        hasCompletedOnboarding = (defaults?.bool(forKey: Keys.onboarded) ?? false) || storedOutcome != .none
        let storedStepKey = defaults?.string(forKey: OnboardingKeys.currentStep) ?? ""
        onboardingStep = storedOutcome == .none && !(defaults?.bool(forKey: Keys.onboarded) ?? false)
            ? OnboardingPage(storageKey: storedStepKey)
            : nil
        let storedDraft = defaults?.string(forKey: OnboardingKeys.aiDraftProvider)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        onboardingAIDraftProvider = Self.isKnownProvider(storedDraft) ? storedDraft : ""
        onboardingUpdatedIncomplete = defaults?.bool(forKey: OnboardingKeys.updatedIncomplete) ?? false
        lastLaunchedAppVersion = defaults?.string(forKey: OnboardingKeys.lastLaunchedVersion) ?? ""
        onboardingScreenRelaunchAttempted = defaults?.bool(forKey: OnboardingKeys.screenRelaunchAttempted) ?? false
        permissionSnoozedDayScreen = defaults?.string(forKey: PermissionReminderKeys.snoozedDayScreen) ?? ""
        permissionSnoozedDayClicking = defaults?.string(forKey: PermissionReminderKeys.snoozedDayClicking) ?? ""
        permissionSnoozedDayAppControl = (defaults?.dictionary(forKey: PermissionReminderKeys.snoozedDayAppControl) as? [String: String]) ?? [:]
        // Missing or unreadable handover mode always falls back to `.ask`, never `.auto`.
        let loadedMode = (defaults?.object(forKey: HandoverKeys.mode) as? String)
            .flatMap(HandoverMode.init(rawValue:)) ?? .ask
        let loadedClaudeSuccessor = (defaults?.object(forKey: HandoverKeys.claudeSuccessor) as? String) ?? ""
        let loadedCodexSuccessor = (defaults?.object(forKey: HandoverKeys.codexSuccessor) as? String) ?? ""
        let loadedClaudeSuccessorModel = Self.sanitizedHandoverModel(defaults?.object(forKey: HandoverKeys.claudeSuccessorModel))
        let loadedCodexSuccessorModel = Self.sanitizedHandoverModel(defaults?.object(forKey: HandoverKeys.codexSuccessorModel))
        let loadedBindings = defaults?.dictionary(forKey: HandoverKeys.autoApprovedAddresses) as? [String: String] ?? [:]
        handoverClaudeSuccessor = loadedClaudeSuccessor
        handoverCodexSuccessor = loadedCodexSuccessor
        handoverClaudeSuccessorModel = loadedClaudeSuccessorModel
        handoverCodexSuccessorModel = loadedCodexSuccessorModel
        handoverAutoApprovedAddresses = loadedBindings
        handoverMode = loadedMode
        aiActivationState = defaults.map(Self.resolveInitialAIActivation(defaults:)) ?? .unconfigured
        let savedLanguage = InterfaceLanguage(rawValue: defaults?.string(forKey: Keys.interfaceLanguage) ?? "") ?? .system
        interfaceLanguage = savedLanguage
        // If an imported or saved `.auto` profile has any eligible successor whose saved binding is missing
        // or differs from the current destination, demote the mode itself to `.ask` so UI and behavior agree.
        if loadedMode == .auto {
            var demotedProviders = Set<String>()
            var changedNotices = Set<String>()
            for limited in LimitedProvider.allCases {
                guard let successor = handoverSuccessor(for: handoverSuccessorID(for: limited), excluding: limited),
                      let currentBinding = handoverAddressBinding(for: successor.providerID) else { continue }
                // A saved model that can't be read doesn't say which one may take over without a question.
                let modelKey = limited == .claude ? HandoverKeys.claudeSuccessorModel : HandoverKeys.codexSuccessorModel
                if let saved = defaults?.object(forKey: modelKey), saved as? String != "",
                   Self.validatedHandoverModel(saved as? String ?? "", for: successor.providerID).isEmpty {
                    demotedProviders.insert(limited.rawValue)
                }
                let approved = loadedBindings[limited.rawValue]
                if approved != currentBinding {
                    demotedProviders.insert(limited.rawValue)
                    if let approved, !approved.isEmpty {
                        changedNotices.insert(limited.rawValue)
                    }
                }
            }
            if !demotedProviders.isEmpty {
                handoverDemotedOnLoad = demotedProviders
                handoverAddressChangedNotices = changedNotices
                handoverMode = .ask
            }
        }
        if defaults != nil {
            AppLocalization.shared.setSelection(savedLanguage, preferredLanguages: preferredLanguages)
        }
    }

    /// Creates an isolated in-memory draft copy that never writes a UserDefaults domain to disk.
    static func makeInMemoryDraft(copying source: AppSettings) -> AppSettings {
        let draft = AppSettings(defaults: nil, preferredLanguages: source.preferredLanguages)
        draft.restoreInMemoryDraft(from: source)
        return draft
    }

    /// Puts an in-memory draft (`makeInMemoryDraft`) back to `source`'s values in place: the drafted fields become
    /// exactly `source`'s, the remembered models and reasoning levels included (also when `source` has none).
    /// With `selectingProvider` the draft's model is the one `selectProvider` would pick for that provider from
    /// `source`'s remembered models, set once, without recording a remembered model `source` doesn't have. Only
    /// fields that differ are assigned. Refuses (false, nothing changed) on settings backed by real preferences.
    @discardableResult
    func restoreInMemoryDraft(from source: AppSettings, selectingProvider providerID: String? = nil) -> Bool {
        guard defaults == nil else {
            assertionFailure("restoreInMemoryDraft is only for in-memory drafts")
            return false
        }
        var targetModel = source.model
        if let providerID, providerID != source.providerID,
           let selected = Self.model(selecting: providerID, remembered: source.providerModels) {
            targetModel = selected
        }
        if model != targetModel { model = targetModel }
        if providerBaseURLs != source.providerBaseURLs { providerBaseURLs = source.providerBaseURLs }
        if providerImageModes != source.providerImageModes { providerImageModes = source.providerImageModes }
        // After the model: setting it records a remembered model, which this puts back to `source`'s.
        if providerModels != source.providerModels { providerModels = source.providerModels }
        if effort != source.effort { effort = source.effort }
        if codexEfforts != source.codexEfforts { codexEfforts = source.codexEfforts }
        if customInstructions != source.customInstructions { customInstructions = source.customInstructions }
        if claudePath != source.claudePath { claudePath = source.claudePath }
        if confirmEveryChange != source.confirmEveryChange { confirmEveryChange = source.confirmEveryChange }
        return true
    }

    /// The model `selectProvider(id)` picks from `remembered`; nil for an unknown or Claude Code-backed preset.
    private static func model(selecting id: String, remembered: [String: String]) -> String? {
        if id == claudeProviderID {
            let last = remembered[claudeProviderID] ?? ""
            return ModelChoice.claude.contains { $0.id == last } ? last : "sonnet"
        }
        guard let preset = ModelPreset.preset(id: id), preset.backend != .claudeCode else { return nil }
        return ModelChoice.apiID(preset: preset, model: remembered[id] ?? preset.defaultModel)
    }

    /// Computes the speech locale for a raw `voiceLocale` string (empty falls back to `Locale.current`).
    /// Used inside Combine sinks where `@Published` emits the new value before the stored property updates.
    static func speechLocale(forVoiceLocale voiceLocale: String) -> Locale {
        let identifier = voiceLocale.trimmingCharacters(in: .whitespacesAndNewlines)
        return identifier.isEmpty ? Locale.current : Locale(identifier: identifier)
    }

    /// The speech locale: the chosen one, else the system's.
    var speechLocale: Locale {
        Self.speechLocale(forVoiceLocale: voiceLocale)
    }

    /// Nil for Apple or a language the selected local model does not cover.
    var voiceModelLanguage: String? {
        VoiceModelLanguages.language(forLocaleIdentifier: speechLocale.identifier, model: voiceAccuracy)
    }

    // MARK: Astra clips

    /// The only model clips go to: GPT-6.3 Astra through Codex (ChatGPT sign-in).
    static let astraClipModelID = "codex/gpt-6.3-astra"

    var isAstraClipModelSelected: Bool { model == Self.astraClipModelID }

    /// Whether Codex may be sent images: its Image input is not Off. Clips are frames of the screen, so Off
    /// blocks them like Screenshots set to Never.
    var codexAcceptsImages: Bool { imageMode(for: .codex) != .never }

    /// Whether Glide takes the clip shortcut from other apps: only once the user agreed and picked Astra.
    /// (With Screenshots set to Never or Codex's Image input Off it is still held, so a press explains why
    /// nothing is recorded.)
    var holdsAstraClipShortcut: Bool { astraClipConsent && isAstraClipModelSelected && astraClipHotKey != nil }

    /// Why a held clip can't be recorded now, as a sentence for the panel (Polish, like the clip's
    /// description); nil when the clip shortcut may work.
    var astraClipBlocker: String? {
        if !astraClipConsent { return L10n.tr("astra.blocker.consent") }
        if !isAstraClipModelSelected { return L10n.tr("astra.blocker.model") }
        if screenshotPolicy == .never { return L10n.tr("astra.blocker.screenshots") }
        if !codexAcceptsImages { return L10n.tr("astra.blocker.codex_images") }
        if astraClipHotKey == nil { return L10n.tr("astra.blocker.shortcut") }
        return nil
    }

    /// Fires (on the main actor, after the new value is stored) when anything that registers a shortcut or
    /// allows an Astra clip changes: the shortcuts, consent, model, Screenshots and the providers' Image input.
    var shortcutAndClipSettingsChanges: AnyPublisher<Void, Never> {
        Publishers.MergeMany(
            $hotKey.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $conversationHotKey.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $astraClipHotKey.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $astraClipConsent.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $model.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $screenshotPolicy.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $providerImageModes.dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        // @Published fires before the stored value changes: deliver on the next main-queue turn.
        .receive(on: DispatchQueue.main)
        .eraseToAnyPublisher()
    }

    /// The configuration a running task keeps when another model was picked meanwhile: the one it started
    /// with, with only the key read again (`key`, by preset id, for the address the task started with: a key
    /// that belongs to another one throws, and nothing is sent). Codex uses the ChatGPT sign-in, so no key is
    /// read for it (no Keychain access).
    nonisolated static func pinnedConfig(_ launched: HTTPModelConfig, presetID: String,
                                         key: (String, URL) throws -> String) rethrows -> HTTPModelConfig {
        var pinned = launched
        let usesKey = launched.backend == .anthropicAPI || launched.backend == .openAI
        pinned.apiKey = try usesKey ? key(presetID, launched.baseURL) : ""
        return pinned
    }

    // MARK: Reasoning effort

    /// The levels Claude Code's `--effort` is offered with (as in Settings).
    static let claudeEffortLevels = ["low", "medium", "high"]

    /// The reasoning levels the selected model can be given, lowest first; empty when Glide can't set one
    /// for it (API providers other than Codex, and Codex models the catalog doesn't know).
    var effortOptions: [String] { effortOptions(for: model) }

    /// The selected model's reasoning level: Claude Code's `effort`, or the level remembered for the Codex
    /// model ("low" until one is picked). Empty when `effortOptions` is. Setting a level the model doesn't
    /// take, or setting one for a model without levels, changes nothing.
    var selectedEffort: String {
        get { reasoningEffort(for: model) }
        set { setReasoningEffort(newValue, for: model) }
    }

    func effortOptions(for modelID: String) -> [String] {
        if let preset = ModelChoice.apiPreset(for: modelID) {
            guard preset.backend == .codex else { return [] }
            return CodexReasoningCatalog.levels(for: ModelChoice.apiModel(for: modelID))
        }
        // A saved level outside the usual three (set before) is still listed: it is what gets sent.
        return Self.claudeEffortLevels.contains(effort) || effort.isEmpty ? Self.claudeEffortLevels : Self.claudeEffortLevels + [effort]
    }

    /// The level a model runs with (see `selectedEffort`).
    func reasoningEffort(for modelID: String) -> String {
        guard let preset = ModelChoice.apiPreset(for: modelID) else { return effort.isEmpty ? "low" : effort }
        guard preset.backend == .codex else { return "" }
        let levels = effortOptions(for: modelID)
        guard !levels.isEmpty else { return "" }
        let saved = codexEfforts[Self.codexEffortKey(modelID)] ?? CodexReasoningCatalog.defaultLevel
        if levels.contains(saved) { return saved }
        return levels.contains(CodexReasoningCatalog.defaultLevel) ? CodexReasoningCatalog.defaultLevel : levels[0]
    }

    func setReasoningEffort(_ level: String, for modelID: String) {
        guard effortOptions(for: modelID).contains(level) else { return }
        if ModelChoice.apiPreset(for: modelID) == nil {
            if effort != level { effort = level }
        } else {
            let key = Self.codexEffortKey(modelID)
            if codexEfforts[key] != level { codexEfforts[key] = level }
        }
    }

    private static func codexEffortKey(_ modelID: String) -> String {
        ModelChoice.apiModel(for: modelID).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Fires (on the main actor, after the new value is stored) when the selected model or its level changes.
    var modelAndEffortChanges: AnyPublisher<Void, Never> {
        Publishers.MergeMany(
            $model.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $effort.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $codexEfforts.dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .eraseToAnyPublisher()
    }

    /// The API provider of the selected model, or nil when Claude Code runs it.
    var apiPreset: ModelPreset? { ModelChoice.apiPreset(for: model) }

    /// Single source of truth for the model currently executing agent tasks (either the temporary
    /// handover substitute or the configured `model`). Never written to disk.
    var effectiveAgentModel: String { activeAgentModelOverride ?? model }
    var effectiveAgentAPIPreset: ModelPreset? { ModelChoice.apiPreset(for: effectiveAgentModel) }
    var effectiveAgentProviderID: String { effectiveAgentAPIPreset?.id ?? Self.claudeProviderID }
    var effectiveAgentUsesClaudeCode: Bool { isAIActivated && effectiveAgentAPIPreset == nil }
    var effectiveAgentEffort: String { reasoningEffort(for: effectiveAgentModel) }
    var isAgentSubstituted: Bool { activeAgentModelOverride != nil }

    /// Sets or clears the temporary in-memory agent model override without mutating `model` or disk preferences.
    func setActiveAgentModelOverride(_ modelID: String?) {
        let normalized = modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = (normalized?.isEmpty == true) ? nil : normalized
        if activeAgentModelOverride != next {
            activeAgentModelOverride = next
        }
    }

    /// Screenshot policy applied for `modelID`, respecting both the global policy and the target model's
    /// image settings and capability.
    func effectiveScreenshotPolicy(for modelID: String) -> ScreenshotPolicy {
        guard screenshotPolicy != .never else { return .never }
        guard let preset = ModelChoice.apiPreset(for: modelID) else { return screenshotPolicy }
        switch imageMode(for: preset) {
        case .never: return .never
        case .always: return screenshotPolicy
        case .automatic:
            return preset.isTextOnly(model: ModelChoice.apiModel(for: modelID)) ? .never : screenshotPolicy
        }
    }

    /// The snapshot the agent loop reads at the start of every turn (for `effectiveAgentModel`).
    /// Per-provider image mode overrides `screenshotPolicy` only for a handover substitute so ordinary
    /// models keep their existing screenshot and Screen Recording behavior unchanged.
    var agentSettings: AgentSettings {
        agentSettings(forModel: effectiveAgentModel, applyModelImagePolicy: isAgentSubstituted)
    }

    /// Snapshot of agent settings targeting an explicit `modelID`.
    func agentSettings(forModel modelID: String, applyModelImagePolicy: Bool = false) -> AgentSettings {
        AgentSettings(model: modelID, effort: effort, maxStepsPerTask: maxStepsPerTask,
                      screenshotPolicy: applyModelImagePolicy ? effectiveScreenshotPolicy(for: modelID) : screenshotPolicy,
                      customInstructions: customInstructions,
                      claudePath: claudePath, instantCommands: instantCommands,
                      aiActivated: isAIActivated)
    }

    // MARK: Anthropic 5.5 -> 5.6 migration

    /// Legacy Anthropic API model ids upgraded once to 5.6 (Haiku stays 5.5; OpenRouter and Claude CLI are untouched).
    nonisolated static let anthropicModel55To56: [String: String] = [
        "claude-sonnet-5-5": "claude-sonnet-5-6",
        "claude-opus-5-5": "claude-opus-5-6",
    ]

    /// One-time migration of saved Anthropic API selections (`model` and `providerModels["anthropic"]`)
    /// from Sonnet/Opus 5.5 to 5.6. Runs only while the migration flag is unset, and writes nothing
    /// (not even the flag) when no Anthropic 5.5 selection is stored, so clean launches keep preferences untouched.
    /// Once a user has migrated or later explicitly selects an Anthropic 5.5 model, the flag prevents overwriting it.
    @discardableResult
    nonisolated static func migrateAnthropicModels55To56IfNeeded(defaults: UserDefaults) -> Bool {
        guard !defaults.bool(forKey: AnthropicModelMigrationKeys.migrated55To56) else { return false }
        var migrated = false
        let anthropicPrefix = ModelPreset.anthropic.id + "/"
        if let savedModel = defaults.string(forKey: Keys.model) {
            let trimmed = savedModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix(anthropicPrefix) {
                let rawModel = String(trimmed.dropFirst(anthropicPrefix.count))
                if let replacement = anthropicModel55To56[rawModel] {
                    defaults.set(anthropicPrefix + replacement, forKey: Keys.model)
                    migrated = true
                }
            }
        }
        if var remembered = defaults.dictionary(forKey: Keys.providerModels) as? [String: String],
           let savedAnthropic = remembered[ModelPreset.anthropic.id] {
            let trimmed = savedAnthropic.trimmingCharacters(in: .whitespacesAndNewlines)
            if let replacement = anthropicModel55To56[trimmed] {
                remembered[ModelPreset.anthropic.id] = replacement
                defaults.set(remembered, forKey: Keys.providerModels)
                migrated = true
            }
        }
        if migrated {
            defaults.set(true, forKey: AnthropicModelMigrationKeys.migrated55To56)
        }
        return migrated
    }

    private func markAnthropic55To56MigrationDoneIfLegacyChoice(modelID: String) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = ModelPreset.anthropic.id + "/"
        guard trimmed.hasPrefix(prefix) else { return }
        let rawModel = String(trimmed.dropFirst(prefix.count))
        if Self.anthropicModel55To56[rawModel] != nil {
            defaults?.set(true, forKey: AnthropicModelMigrationKeys.migrated55To56)
        }
    }

    // MARK: Anthropic Opus 5.6 data-retention fallback

    /// Model id saved for the built-in Anthropic preset when Opus 5.6 is rejected for lacking 30-day data retention.
    nonisolated static let anthropicOpus55FallbackModel = "claude-opus-5-5"
    nonisolated static let anthropicOpus55FallbackModelID = ModelPreset.anthropic.id + "/" + anthropicOpus55FallbackModel

    /// Shared fallback entry point for an Anthropic Opus 5.6 data-retention refusal (used by agent tasks,
    /// future interpretation turns in ticket 41, and model-selection checks). Applies only to the built-in
    /// Anthropic preset (`anthropic` on an Anthropic host) with an Opus 5.6 model; OpenRouter and custom
    /// endpoints are left untouched. Returns the localized message to display, or nil when not applicable.
    @discardableResult
    func handleAnthropicDataRetentionRefusal(for config: HTTPModelConfig) -> String? {
        guard config.isAnthropicPreset, HTTPModelConfig.isOpus56Model(config.model) else { return nil }
        return applyAnthropicOpus55Fallback(modelID: ModelChoice.apiID(preset: .anthropic, model: config.model))
    }

    /// Shared fallback entry point when only the Hyperglide model id (e.g. `"anthropic/claude-opus-5-6"`) is known.
    /// Persists `claude-opus-5-5` and marks `migration.anthropicModels55To56.v060` done so restart never migrates
    /// back to 5.6. Returns:
    /// - `dataRetentionSwitchedMessage` if the active model was switched to Opus 5.5,
    /// - `dataRetentionRememberedMessage` if only the saved Anthropic choice was updated (active model unchanged),
    /// - `dataRetentionMessage` if neither matched (e.g. user already moved to another Anthropic model),
    /// - `nil` if outside the built-in Anthropic Opus 5.6 scope.
    @discardableResult
    func applyAnthropicOpus55Fallback(modelID: String) -> String? {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let preset = ModelChoice.apiPreset(for: trimmed),
              preset.id == ModelPreset.anthropic.id,
              HTTPModelConfig.isAnthropicHost(baseURL(for: preset)) else { return nil }
        let rawModel = ModelChoice.apiModel(for: trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
        guard HTTPModelConfig.isOpus56Model(rawModel) else { return nil }

        if model.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
            defaults?.set(true, forKey: AnthropicModelMigrationKeys.migrated55To56)
            model = Self.anthropicOpus55FallbackModelID
            return HTTPModelErrors.dataRetentionSwitchedMessage
        } else if providerModels[ModelPreset.anthropic.id]?.trimmingCharacters(in: .whitespacesAndNewlines) == rawModel {
            defaults?.set(true, forKey: AnthropicModelMigrationKeys.migrated55To56)
            setRememberedModel(Self.anthropicOpus55FallbackModel, for: ModelPreset.anthropic.id)
            return HTTPModelErrors.dataRetentionRememberedMessage
        }
        return HTTPModelErrors.dataRetentionMessage
    }

    // MARK: Legacy workMode migration

    // Existing guidance-only and interrupted profiles must not silently acquire unattended control.
    nonisolated static func migrateLegacyWorkModeIfNeeded(defaults: UserDefaults) -> Bool {
        let saved = defaults.object(forKey: ConfirmationKeys.confirmEveryChange) as? Bool ?? false
        guard !defaults.bool(forKey: ConfirmationKeys.migratedLegacyWorkMode) else { return saved }
        if let oldMode = defaults.object(forKey: LegacyWorkModeKeys.workMode) {
            if oldMode as? String == LegacyWorkModeKeys.doForMeRawValue { return saved }
        } else {
            guard defaults.object(forKey: Keys.onboarded) as? Bool == false else { return saved }
        }
        defaults.set(true, forKey: ConfirmationKeys.confirmEveryChange)
        defaults.set(true, forKey: ConfirmationKeys.migratedLegacyWorkMode)
        return true
    }

    // MARK: Built-in commands turned off

    /// Saves which built-in commands are off. A command that must stay available (`canBeDisabled`) is left out.
    func setDisabledCommands(_ families: Set<CommandFamily>) {
        let allowed = families.filter(\.canBeDisabled)
        if disabledCommands != allowed { disabledCommands = allowed }
    }

    // MARK: Interpretation of requests for the Shelf

    func markInterpretationNoticeSeen() {
        hasSeenInterpretationNotice = true
        defaults?.set(true, forKey: InterpretationKeys.noticeSeen)
    }

    // MARK: Agents over MCP

    /// Writes the marker again also when it is already on: the last try may have failed.
    func setMCPAccessBlocked(_ blocked: Bool) {
        guard let defaults else { return }
        if blocked { privacyMarkerHandler?.recordPrivacyTightening(.mcpAccess) }
        mcpAccessBlocked = blocked
        defaults.set(blocked, forKey: MCPKeys.blocked)
        if !blocked { privacyMarkerHandler?.clearPrivacyTightening(.mcpAccess) }
    }

    // MARK: Apple Speech consent (R6)

    /// Saves the user's answer for Apple Speech and publishes it at once, on the main actor, only when it changed:
    /// whoever ends a speech session on revocation (`.denied`) subscribes to `$appleSpeechConsent`. Refused, changing
    /// nothing, on settings without preferences (in-memory drafts of the AI provider center and onboarding): a draft
    /// never grants or revokes.
    func setAppleSpeechConsent(_ consent: AppleSpeechConsent) {
        guard let defaults else { return }
        if consent == .denied {
            privacyMarkerHandler?.recordPrivacyTightening(.appleSpeechConsent)
        }
        defaults.set(consent.rawValue, forKey: SpeechConsentKeys.appleSpeech)
        if consent == .granted {
            privacyMarkerHandler?.clearPrivacyTightening(.appleSpeechConsent)
        }
        guard appleSpeechConsent != consent else { return }
        appleSpeechConsent = consent
    }

    // MARK: AI activation & 0.5.1 migration

    var isAIActivated: Bool { aiActivationState == .activated }
    var isAISkipped: Bool { aiActivationState == .skipped }
    var usesClaudeCode: Bool { isAIActivated && apiPreset == nil }
    var barModelID: String { isAIActivated ? effectiveAgentModel : Self.unselectedModelID }
    var canCompleteOnboarding: Bool { isAIActivated || isAISkipped }
    /// Once completed or skipped, onboarding never comes back on its own, even if permissions are missing.
    var isOnboardingFinished: Bool { hasCompletedOnboarding || onboardingOutcome != .none }

    func needsSetup(missingRequiredPermissions: Bool) -> Bool {
        !isOnboardingFinished
    }

    /// True when onboarding already completed earlier and reopened while required macOS permissions are missing.
    func onboardingReturnsForPermissionsOnly(missingRequiredPermissions: Bool) -> Bool {
        isOnboardingFinished && missingRequiredPermissions && canCompleteOnboarding
    }

    /// Saves the current step immediately while onboarding is unfinished. Ignored once completed or skipped.
    func recordOnboardingStep(_ page: OnboardingPage) {
        guard !isOnboardingFinished else { return }
        if onboardingUpdatedIncomplete { onboardingUpdatedIncomplete = false }
        if onboardingStep != page { onboardingStep = page }
    }

    /// Saves the non-secret AI provider draft for step 3 while onboarding is unfinished. Never activates AI.
    func recordOnboardingAIDraft(_ providerID: String) {
        guard !isOnboardingFinished else { return }
        let normalized = Self.isKnownProvider(providerID) ? providerID : ""
        if onboardingAIDraftProvider != normalized { onboardingAIDraftProvider = normalized }
    }

    /// Marks onboarding finished through the wizard and clears transient progress to terminal values.
    func markOnboardingCompleted() {
        ensureAIMigrationMarkedIfUnconfigured()
        if onboardingOutcome != .completed { onboardingOutcome = .completed }
        if !hasCompletedOnboarding { hasCompletedOnboarding = true }
        if onboardingStep != nil { onboardingStep = nil }
        if !onboardingAIDraftProvider.isEmpty { onboardingAIDraftProvider = "" }
        if onboardingUpdatedIncomplete { onboardingUpdatedIncomplete = false }
        if onboardingScreenRelaunchAttempted { onboardingScreenRelaunchAttempted = false }
    }

    /// Marks onboarding ended via "Skip setup" without changing active AI or any user settings.
    /// Once onboarding is already finished, "Skip setup" writes nothing at all.
    func markOnboardingSkipped() {
        guard !isOnboardingFinished else { return }
        ensureAIMigrationMarkedIfUnconfigured()
        if onboardingOutcome != .skipped { onboardingOutcome = .skipped }
        if !hasCompletedOnboarding { hasCompletedOnboarding = true }
        if onboardingStep != nil { onboardingStep = nil }
        if !onboardingAIDraftProvider.isEmpty { onboardingAIDraftProvider = "" }
        if onboardingUpdatedIncomplete { onboardingUpdatedIncomplete = false }
        if onboardingScreenRelaunchAttempted { onboardingScreenRelaunchAttempted = false }
    }

    /// Records whether the user explicitly triggered a relaunch from the Screen permission step.
    func setOnboardingScreenRelaunchAttempted(_ attempted: Bool) {
        if onboardingScreenRelaunchAttempted != attempted {
            onboardingScreenRelaunchAttempted = attempted
        }
    }

    /// Local calendar day stamp ("yyyy-MM-dd") when the user chose "Not now" for `kind`, or `""`.
    func permissionReminderSnoozedDay(for kind: PermissionKind) -> String {
        switch kind {
        case .screenRecording: return permissionSnoozedDayScreen
        case .accessibility: return permissionSnoozedDayClicking
        case .microphone, .speechRecognition: return ""
        }
    }

    /// Persists the local calendar day stamp for "Not now" without ever removing the controlled key.
    func setPermissionReminderSnoozedDay(_ day: String, for kind: PermissionKind) {
        switch kind {
        case .screenRecording:
            if permissionSnoozedDayScreen != day { permissionSnoozedDayScreen = day }
        case .accessibility:
            if permissionSnoozedDayClicking != day { permissionSnoozedDayClicking = day }
        case .microphone, .speechRecognition:
            break
        }
    }

    /// Local calendar day stamp ("yyyy-MM-dd") when the user chose "Not now" for per-app denial of `appName`, or `""`.
    func permissionReminderSnoozedDay(forApp appName: String) -> String {
        let key = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return "" }
        return permissionSnoozedDayAppControl[key] ?? ""
    }

    /// Persists the local calendar day stamp for per-app denial of `appName` (separate from overall Accessibility).
    func setPermissionReminderSnoozedDay(_ day: String, forApp appName: String) {
        let key = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        if permissionSnoozedDayAppControl[key] != day {
            var next = permissionSnoozedDayAppControl
            next[key] = day
            permissionSnoozedDayAppControl = next
        }
    }

    /// Records the running version stamp after the launch policy has been evaluated.
    func recordLaunchedVersion(_ version: String, markUpdatedIncomplete: Bool) {
        if markUpdatedIncomplete, !isOnboardingFinished, onboardingStep == nil, !onboardingUpdatedIncomplete {
            onboardingUpdatedIncomplete = true
        }
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, lastLaunchedAppVersion != trimmed else { return }
        lastLaunchedAppVersion = trimmed
    }

    /// Ensures setting `hasCompletedOnboarding = true` on a new profile never triggers the 0.5.1 auto-activation heuristic.
    private func ensureAIMigrationMarkedIfUnconfigured() {
        guard let defaults, aiActivationState == .unconfigured, !defaults.bool(forKey: ActivationKeys.aiMigrationDone) else {
            return
        }
        defaults.set(AIActivationState.unconfigured.rawValue, forKey: ActivationKeys.aiActivationState)
        defaults.set(true, forKey: ActivationKeys.aiMigrationDone)
    }

    /// Detects whether `defaults` holds settings from an existing profile (excluding a brand-new `SettingsGuard` fresh start).
    nonisolated static func detectExistingProfile(defaults: UserDefaults) -> Bool {
        let startedFresh = defaults.object(forKey: ControlledSettings.startedFreshKey) != nil
        let freshOnlyKeys = Set(strictPrivacy.keys)
        for key in savedKeys where key != OnboardingKeys.lastLaunchedVersion {
            if startedFresh && freshOnlyKeys.contains(key) { continue }
            if defaults.object(forKey: key) != nil { return true }
        }
        return false
    }

    /// Activates AI with `newModel` (or the current model). The provider becomes a saved connection, shown again
    /// if it was hidden, also when the model doesn't change. False, changing nothing, while `activationBusyProblem`
    /// refuses; callers that write a key or an address first ask it before that.
    @discardableResult
    func activateAI(model newModel: String? = nil) -> Bool {
        guard activationBusyProblem() == nil else { return false }
        // A newer decision: a quick choice still checked ends without an answer (its own activation comes after it ended).
        if checkingModelID != nil { cancelModelSelection() }
        if let newModel {
            let trimmed = newModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, model != trimmed {
                model = trimmed
            }
        }
        if aiActivationState != .activated {
            aiActivationState = .activated
        } else {
            defaults?.set(aiActivationState.rawValue, forKey: ActivationKeys.aiActivationState)
            defaults?.set(true, forKey: ActivationKeys.aiMigrationDone)
        }
        if !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { markProviderSaved(providerID) }
        onModelActivated()
        return true
    }

    /// Called after every activation (`activateAI`: a quick choice, a command, Settings, onboarding), also of the
    /// model already active: what an older check said against it no longer stands. Set by the app delegate.
    var onModelActivated: @MainActor () -> Void = {}

    /// Skips AI for now. False, changing nothing, while the activation is busy (`activationBusyProblem`).
    @discardableResult
    func skipAI() -> Bool {
        guard activationBusyProblem() == nil else { return false }
        if checkingModelID != nil { cancelModelSelection() } // As in `activateAI`: the newer decision wins.
        if aiActivationState != .skipped {
            aiActivationState = .skipped
        } else {
            defaults?.set(aiActivationState.rawValue, forKey: ActivationKeys.aiActivationState)
            defaults?.set(true, forKey: ActivationKeys.aiMigrationDone)
        }
        return true
    }

    func resetAIActivation() {
        if aiActivationState != .unconfigured {
            aiActivationState = .unconfigured
        } else {
            defaults?.set(aiActivationState.rawValue, forKey: ActivationKeys.aiActivationState)
            defaults?.set(true, forKey: ActivationKeys.aiMigrationDone)
        }
    }

    func persistMigratedAIActivationIfNeeded() {
        guard let defaults else { return }
        let migrated = Self.migrateAIActivationIfNeeded(defaults: defaults)
        if aiActivationState != migrated {
            aiActivationState = migrated
        }
    }

    /// Distinguishes clean profile, interrupted onboarding, explicit skip, completed 0.5.1 onboarding
    /// without a stored `model` key (default Sonnet), and a stored model without mutating defaults.
    nonisolated static func resolveInitialAIActivation(defaults: UserDefaults) -> AIActivationState {
        if let raw = defaults.string(forKey: ActivationKeys.aiActivationState),
           let stored = AIActivationState(rawValue: raw) {
            return stored
        }
        if defaults.bool(forKey: ActivationKeys.aiMigrationDone) {
            return .unconfigured
        }
        if let outcomeRaw = defaults.string(forKey: OnboardingKeys.outcome),
           let outcome = OnboardingOutcome(rawValue: outcomeRaw),
           outcome != .none {
            return .unconfigured
        }
        let savedModel = defaults.string(forKey: Keys.model)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasSavedModel = !savedModel.isEmpty
        let hasCompleted = defaults.bool(forKey: Keys.onboarded)
        return (hasSavedModel || hasCompleted) ? .activated : .unconfigured
    }

    /// One-time migration from 0.5.1 preferences after `LegacyDataMigration`. Preserves explicit skip
    /// and never resets user choices across restarts.
    @discardableResult
    nonisolated static func migrateAIActivationIfNeeded(defaults: UserDefaults = .standard) -> AIActivationState {
        if defaults.bool(forKey: ActivationKeys.aiMigrationDone) {
            return resolveInitialAIActivation(defaults: defaults)
        }
        let resolved = resolveInitialAIActivation(defaults: defaults)
        defaults.set(resolved.rawValue, forKey: ActivationKeys.aiActivationState)
        defaults.set(true, forKey: ActivationKeys.aiMigrationDone)
        return resolved
    }

    // MARK: One activation rule & quick model selection

    /// Whether a task, a pause, a held clip or a clip analysis runs now (set by the app delegate). While it is true
    /// no model is activated and AI isn't skipped; another, inactive connection can still be saved. Separate from
    /// `isConnectionInUse`, which guards one service's key and address.
    var isActivationBusy: @MainActor () -> Bool = { false }

    /// The one activation rule, asked by every path before its first write (a key included) and again after any wait:
    /// why the active model can't change now, localized, or nil.
    func activationBusyProblem() -> String? {
        isActivationBusy() ? L10n.tr("local_cmd.busy_task") : nil
    }

    /// The model a quick choice (`requestModelSelection`) is checking now; nil when none is. The active model's label
    /// stays until the check confirms the choice.
    @Published private(set) var checkingModelID: String?

    /// Grows with every quick choice and cancel: only the newest request may write or answer. A caller that keeps
    /// the value of its own request cancels only that one, never a newer choice made elsewhere.
    private(set) var modelSelectionGeneration: UInt64 = 0

    /// The readiness check a quick choice waits for; nil = `modelReadinessProblem(forModel:keys:services:)`. For tests.
    var modelReadinessCheck: (@MainActor (String, APIKeyStore) async throws -> String?)?
    /// What the check and the marks of a quick choice read outside Glide's state (Codex's account, OpenCode's sign-in).
    var modelReadinessServices: ModelReadinessServices = .live

    private(set) var modelSelectionTask: Task<Void, Never>?
    /// The waiting choice's owner, told once when it ends without an answer (`cancelModelSelection`, a newer request).
    private var modelSelectionOnCancel: (@MainActor () -> Void)?

    /// What a quick choice must still find when it starts and after its check: the activation, the active connection
    /// and the target, each as `ModelReadinessTarget` (configuration, address, key and its revision, account), and
    /// whether the target is hidden.
    private struct ModelSelectionMark {
        let activation: AIActivationState
        let active: ModelReadinessTarget
        let target: ModelReadinessTarget
        let targetHidden: Bool

        /// The account rules of `ModelReadinessTarget.accountContinues`: a first confirmation is no change, nor is a
        /// sign-out of the service being left, nor (`failed`) the target's sign-out the check saw. An OpenCode sign-in
        /// that stays unreadable is no change either: leaving such a service stays possible; activating it is refused.
        func stillMatches(_ later: ModelSelectionMark, failed: Bool) -> Bool {
            func kept(_ before: ModelReadinessTarget, _ after: ModelReadinessTarget, failed: Bool) -> Bool {
                guard before.configurationMatches(after) else { return false }
                return before.accountContinues(to: after, failed: failed)
                    || (before.openCodeSignIn == .unknown && after.openCodeSignIn == .unknown)
            }
            return activation == later.activation && targetHidden == later.targetHidden
                && kept(active, later.active, failed: true) && kept(target, later.target, failed: failed)
        }
    }

    private func modelSelectionMark(_ modelID: String, keys: APIKeyStore) -> ModelSelectionMark {
        let target = readinessTarget(for: modelID, keys: keys, services: modelReadinessServices)
        return ModelSelectionMark(activation: aiActivationState,
                                  active: readinessTarget(for: model, keys: keys, services: modelReadinessServices),
                                  target: target, targetHidden: hiddenProviders.contains(target.providerID))
    }

    /// A task, a pause or a clip, or a connection a task holds.
    private func modelSelectionRefusal(targetProviderID: String) -> String? {
        if let busy = activationBusyProblem() { return busy }
        return isConnectionInUse(providerID) || isConnectionInUse(targetProviderID) ? L10n.tr("provider.key.in_use") : nil
    }

    /// `modelSelectionRefusal`, or a change of the active connection or the target since the click (`failed`: the
    /// check said not ready, so the sign-out it saw is its answer, not a change).
    private func modelSelectionStop(_ modelID: String, keys: APIKeyStore, since mark: ModelSelectionMark,
                                    failed: Bool = false) -> String? {
        if let refusal = modelSelectionRefusal(targetProviderID: mark.target.providerID) { return refusal }
        let now = modelSelectionMark(modelID, keys: keys)
        return mark.stillMatches(now, failed: failed) ? nil : L10n.tr("provider.detail.changed_elsewhere")
    }

    /// A quick model choice (both bars, voice and local commands, a clip's button): checks `id` with
    /// `modelReadinessProblem`, then activates it if nothing changed since the click. One answer on the main actor:
    /// nil once the model is active, else a localized reason (at once when refused before any wait). A newer request or
    /// `cancelModelSelection` ends this one without an answer, calling its `onCancel` once, at once. A refusal changes
    /// nothing, Astra's clip consent included.
    func requestModelSelection(_ id: String, keys: APIKeyStore, onCancel: (@MainActor () -> Void)? = nil,
                               completion: @escaping @MainActor (String?) -> Void) {
        cancelModelSelection()
        let modelID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let mark = modelSelectionMark(modelID, keys: keys)
        if let refusal = modelSelectionRefusal(targetProviderID: mark.target.providerID) { return completion(refusal) }
        guard !modelID.isEmpty else { return completion(L10n.tr("model.none_chosen")) }
        let generation = modelSelectionGeneration
        let check = modelReadinessCheck
        checkingModelID = modelID
        modelSelectionOnCancel = onCancel
        modelSelectionTask = Task { @MainActor [weak self] in
            // Changed between the click and this start: nothing is asked of the changed service.
            guard let self, self.modelSelectionGeneration == generation else { return }
            if let stop = self.modelSelectionStop(modelID, keys: keys, since: mark) {
                self.finishModelSelection()
                return completion(stop)
            }
            let problem: String?
            do {
                if let check {
                    problem = try await check(modelID, keys)
                } else {
                    problem = try await self.modelReadinessProblem(forModel: modelID, keys: keys,
                                                                   services: self.modelReadinessServices)
                }
            } catch {
                // Cancelled from inside while still the newest request: ends unconfirmed.
                guard self.modelSelectionGeneration == generation, !Task.isCancelled else { return }
                self.finishModelSelection()
                return completion(L10n.tr("codex.status.not_checked"))
            }
            guard self.modelSelectionGeneration == generation, !Task.isCancelled else { return }
            self.finishModelSelection()
            // Before the answer and before "already active": the same id activated elsewhere with another address,
            // key or account is a change too.
            if let stop = self.modelSelectionStop(modelID, keys: keys, since: mark, failed: problem != nil) {
                return completion(stop)
            }
            if let problem { return completion(problem) }
            // Never activated on an OpenCode sign-in that can't be looked at, whatever the check said.
            if mark.target.openCodeSignIn == .unknown { return completion(L10n.tr("provider.opencode.account_unverified")) }
            // The model already active too: its activation confirms the check (`onModelActivated`).
            completion(self.activateAI(model: modelID) ? nil : (self.activationBusyProblem() ?? L10n.tr("local_cmd.busy_task")))
        }
    }

    /// Ends the quick choice being checked, without an answer and without changing anything.
    func cancelModelSelection() {
        modelSelectionGeneration &+= 1
        modelSelectionTask?.cancel()
        modelSelectionTask = nil
        if checkingModelID != nil { checkingModelID = nil }
        let onCancel = modelSelectionOnCancel
        modelSelectionOnCancel = nil
        onCancel?()
    }

    private func finishModelSelection() {
        modelSelectionTask = nil
        modelSelectionOnCancel = nil
        if checkingModelID != nil { checkingModelID = nil }
    }

    // MARK: Providers

    /// The id the provider picker uses for Claude Code.
    static let claudeProviderID = "claude"

    /// The provider of the selected model: a preset id, or `claudeProviderID`.
    var providerID: String { apiPreset?.id ?? Self.claudeProviderID }

    /// Switches to a provider, restoring the model last used with it (else its default model).
    func selectProvider(_ id: String) {
        guard id != providerID else { return }
        if let selected = Self.model(selecting: id, remembered: providerModels) {
            model = selected
        }
    }

    /// The model last used with a provider (its default model if none).
    func lastModel(for preset: ModelPreset) -> String {
        providerModels[preset.id] ?? preset.defaultModel
    }

    /// Updates the remembered model for `providerID` without changing the active `model` or `aiActivationState`.
    func setRememberedModel(_ modelName: String, for providerID: String) {
        let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if providerID == ModelPreset.anthropic.id, Self.anthropicModel55To56[trimmed] != nil {
            defaults?.set(true, forKey: AnthropicModelMigrationKeys.migrated55To56)
        }
        if providerModels[providerID] != trimmed {
            providerModels[providerID] = trimmed
        }
    }

    /// Whether a model of this provider was ever selected.
    func hasUsed(_ preset: ModelPreset) -> Bool { providerModels[preset.id] != nil }

    // MARK: Plan-limit handover (Preview 10)

    /// Maximum length accepted for a persisted handover successor model id.
    nonisolated static let maxHandoverModelLength = 200

    /// Returns a trimmed single-line model id when `raw` is a short `String` free of control characters and line
    /// breaks; anything else (wrong type, control characters, >200 chars) counts as no model chosen (`""`).
    nonisolated static func sanitizedHandoverModel(_ raw: Any?) -> String {
        guard let text = raw as? String else { return "" }
        guard text.count <= maxHandoverModelLength else { return "" }
        let forbidden = CharacterSet.controlCharacters.union(.newlines)
        guard text.unicodeScalars.allSatisfy({ !forbidden.contains($0) }) else { return "" }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// Validates a sanitized model id against `providerID`: Claude accepts only `ModelChoice.claude`; API/Codex/local
    /// providers accept any non-empty model id prefixed with `providerID + "/"`.
    nonisolated static func validatedHandoverModel(_ raw: String, for providerID: String) -> String {
        let sanitized = sanitizedHandoverModel(raw)
        guard !sanitized.isEmpty else { return "" }
        if providerID == claudeProviderID {
            return ModelChoice.claude.contains(where: { $0.id == sanitized }) ? sanitized : ""
        }
        guard let preset = ModelPreset.preset(id: providerID),
              ModelChoice.apiPreset(for: sanitized)?.id == preset.id else { return "" }
        let rawModel = ModelChoice.apiModel(for: sanitized).trimmingCharacters(in: .whitespaces)
        return rawModel.isEmpty ? "" : ModelChoice.apiID(preset: preset, model: rawModel)
    }

    /// Returns the raw configured successor provider id (possibly empty or pointing to a removed connection).
    func handoverSuccessorID(for limited: LimitedProvider) -> String {
        switch limited {
        case .claude: return handoverClaudeSuccessor.trimmingCharacters(in: .whitespacesAndNewlines)
        case .codex: return handoverCodexSuccessor.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Returns the sanitized configured successor model id for `limited` (`""` = use provider's last used model).
    func handoverSuccessorModelID(for limited: LimitedProvider) -> String {
        switch limited {
        case .claude: return Self.sanitizedHandoverModel(handoverClaudeSuccessorModel)
        case .codex: return Self.sanitizedHandoverModel(handoverCodexSuccessorModel)
        }
    }

    /// Sets the successor provider id (and optional explicit full model id) for `limited`, writing `""` (never removing
    /// keys) when none is chosen or when `model` is omitted (which falls back to the provider's last used model).
    /// Never modifies `model` or `providerModels`.
    func setHandoverSuccessor(_ providerID: String, model modelID: String? = nil, for limited: LimitedProvider) {
        let trimmed = providerID.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextProvider = (trimmed == limited.providerID) ? "" : trimmed
        let nextModel: String
        if nextProvider.isEmpty {
            nextModel = ""
        } else if let modelID {
            nextModel = Self.validatedHandoverModel(modelID, for: nextProvider)
        } else {
            nextModel = ""
        }
        handoverAddressChangedNotices.remove(limited.rawValue)
        handoverDemotedOnLoad.remove(limited.rawValue)

        let oldProvider: String
        let oldModel: String
        switch limited {
        case .claude:
            oldProvider = handoverClaudeSuccessor
            oldModel = handoverClaudeSuccessorModel
        case .codex:
            oldProvider = handoverCodexSuccessor
            oldModel = handoverCodexSuccessorModel
        }

        let providerChanged = oldProvider != nextProvider
        let modelChanged = oldModel != nextModel

        suppressHandoverChangeCallback = true
        defer { suppressHandoverChangeCallback = false }

        switch limited {
        case .claude:
            if providerChanged { handoverClaudeSuccessor = nextProvider }
            if modelChanged { handoverClaudeSuccessorModel = nextModel }
        case .codex:
            if providerChanged { handoverCodexSuccessor = nextProvider }
            if modelChanged { handoverCodexSuccessorModel = nextModel }
        }

        // Changing only the model under `.auto` keeps the mode and existing address binding intact.
        if handoverMode == .auto, providerChanged || (!modelChanged && handoverAutoApprovedAddresses[limited.rawValue] == nil) {
            recordAutoAddressBinding(for: limited)
        }
        if providerChanged || modelChanged || handoverMode == .auto {
            onHandoverSettingsChanged()
        }
    }

    /// Parses a picker tag (`""`, `"haiku"`, `"codex/gpt-6.2-sol"`, `"lmstudio/"`) and saves connection + model together.
    func setHandoverSuccessorModelSelection(_ selection: String, for limited: LimitedProvider) {
        let sanitized = Self.sanitizedHandoverModel(selection)
        guard !sanitized.isEmpty else {
            setHandoverSuccessor("", model: nil, for: limited)
            return
        }
        if let preset = ModelChoice.apiPreset(for: sanitized) {
            let rawModel = ModelChoice.apiModel(for: sanitized).trimmingCharacters(in: .whitespaces)
            let explicitModel: String? = rawModel.isEmpty ? nil : ModelChoice.apiID(preset: preset, model: rawModel)
            setHandoverSuccessor(preset.id, model: explicitModel, for: limited)
            return
        }
        if ModelChoice.claude.contains(where: { $0.id == sanitized }) {
            setHandoverSuccessor(Self.claudeProviderID, model: sanitized, for: limited)
        }
    }

    /// Demotes `.auto` to `.ask` (persisted and protected by a privacy marker) whenever a configured successor's
    /// address, key, account, executable path, or hidden state changes. Keeps the address-changed warning flag
    /// so Settings explains why `.ask` is selected.
    @discardableResult
    func demoteHandoverAutoToAskIfMatches(providerID: String, addressChanged: Bool) -> Bool {
        let matched = LimitedProvider.allCases.filter { handoverSuccessorID(for: $0) == providerID }
        guard !matched.isEmpty else { return false }
        var changedBinding = false
        var nextBindings = handoverAutoApprovedAddresses
        for limited in matched where nextBindings.removeValue(forKey: limited.rawValue) != nil {
            changedBinding = true
        }
        if changedBinding {
            handoverAutoApprovedAddresses = nextBindings
        }
        guard handoverMode == .auto else { return false }
        if addressChanged {
            for limited in matched {
                handoverAddressChangedNotices.insert(limited.rawValue)
            }
        }
        handoverMode = .ask
        return true
    }

    /// Records the currently visible destination for every configured successor (called when entering `.auto`).
    func approveCurrentAutoAddresses() {
        var next = handoverAutoApprovedAddresses
        for limited in LimitedProvider.allCases {
            let id = handoverSuccessorID(for: limited)
            if let binding = handoverAddressBinding(for: id) {
                next[limited.rawValue] = binding
            } else {
                next.removeValue(forKey: limited.rawValue)
            }
        }
        if handoverAutoApprovedAddresses != next {
            handoverAutoApprovedAddresses = next
        }
    }

    private func recordAutoAddressBinding(for limited: LimitedProvider) {
        let id = handoverSuccessorID(for: limited)
        var next = handoverAutoApprovedAddresses
        if let binding = handoverAddressBinding(for: id) {
            next[limited.rawValue] = binding
        } else {
            next.removeValue(forKey: limited.rawValue)
        }
        if handoverAutoApprovedAddresses != next {
            handoverAutoApprovedAddresses = next
        }
    }

    /// Canonical non-secret binding of provider id and destination URL used to detect address changes for `.auto`.
    func handoverAddressBinding(for providerID: String) -> String? {
        let trimmed = providerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, Self.isKnownProvider(trimmed) else { return nil }
        if trimmed == Self.claudeProviderID {
            return "\(Self.claudeProviderID)|cli"
        }
        guard let preset = ModelPreset.preset(id: trimmed) else { return nil }
        var urlString = baseURL(for: preset).absoluteString
        while urlString.hasSuffix("/") { urlString.removeLast() }
        return "\(preset.id)|\(urlString)"
    }

    /// Scheme, host, and port only (no path, query, or fragment), so `http://` stays visible in the UI.
    nonisolated static func schemeHostPort(of url: URL) -> String {
        guard let scheme = url.scheme?.lowercased(), let host = url.host else { return url.absoluteString }
        let hostText = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        if let port = url.port {
            return "\(scheme)://\(hostText):\(port)"
        }
        return "\(scheme)://\(hostText)"
    }

    /// Display name used in handover UI (never catalog titles like "Ollama (lokalna)").
    func handoverProviderDisplayName(for providerID: String) -> String {
        if providerID == Self.claudeProviderID { return "Claude" }
        guard let preset = ModelPreset.preset(id: providerID) else { return providerID }
        let rawModel = lastModel(for: preset)
        return preset.makeConfig(model: rawModel, systemPrompt: "", baseURL: baseURL(for: preset)).providerName
    }

    /// One eligible provider section in Settings → AI → "When a limit runs out", containing its models
    /// in the same order as the command bar's model menu.
    struct HandoverSuccessorSection: Identifiable, Equatable {
        let id: String
        let title: String
        let choices: [HandoverSuccessor]
    }

    /// Builds `HandoverSuccessor` for `providerID` when it is still an eligible configured connection.
    /// When `explicitModelID` is nil and `providerID` is the configured successor for `excluded`, uses the saved
    /// handover successor model (falling back to the provider's last used model when empty or invalid).
    func handoverSuccessor(for providerID: String, modelID explicitModelID: String? = nil,
                           excluding excluded: LimitedProvider) -> HandoverSuccessor? {
        let id = providerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id != excluded.providerID, Self.isKnownProvider(id) else { return nil }
        guard isEligibleHandoverSuccessor(id) else { return nil }

        let savedModel: String
        if let explicitModelID {
            savedModel = Self.sanitizedHandoverModel(explicitModelID)
        } else if id == handoverSuccessorID(for: excluded) {
            savedModel = handoverSuccessorModelID(for: excluded)
        } else {
            savedModel = ""
        }

        if id == Self.claudeProviderID {
            let modelID: String
            if savedModel.isEmpty || ModelChoice.apiPreset(for: savedModel) != nil {
                let last = providerModels[Self.claudeProviderID] ?? ""
                modelID = ModelChoice.claude.contains(where: { $0.id == last }) ? last : "sonnet"
            } else {
                // Unknown Claude model id falls back to today's rule ("sonnet").
                modelID = ModelChoice.claude.contains(where: { $0.id == savedModel }) ? savedModel : "sonnet"
            }
            return HandoverSuccessor(
                providerID: Self.claudeProviderID,
                modelID: modelID,
                providerName: "Claude",
                modelDisplayName: modelID,
                destinationAddress: nil,
                isLoopback: false
            )
        }
        guard let preset = ModelPreset.preset(id: id) else { return nil }
        let rawModel: String
        if !savedModel.isEmpty, ModelChoice.apiPreset(for: savedModel)?.id == preset.id {
            let extracted = ModelChoice.apiModel(for: savedModel).trimmingCharacters(in: .whitespaces)
            rawModel = extracted.isEmpty ? lastModel(for: preset) : extracted
        } else {
            rawModel = lastModel(for: preset)
        }
        let modelID = ModelChoice.apiID(preset: preset, model: rawModel)
        let effectiveURL = baseURL(for: preset)
        let providerName = preset.makeConfig(model: rawModel, systemPrompt: "", baseURL: effectiveURL).providerName
        let showsAddress = preset.allowsCustomBaseURL
        let loopback = showsAddress && Self.isLoopback(effectiveURL)
        let address: String? = showsAddress ? (loopback ? nil : Self.schemeHostPort(of: effectiveURL)) : nil
        return HandoverSuccessor(
            providerID: preset.id,
            modelID: modelID,
            providerName: providerName,
            modelDisplayName: rawModel,
            destinationAddress: address,
            isLoopback: loopback
        )
    }

    /// True when `id` is a saved (or installed Claude Code) connection and not hidden/removed.
    func isEligibleHandoverSuccessor(_ id: String) -> Bool {
        guard Self.isKnownProvider(id), !isProviderHidden(id) else { return false }
        if savedProviders.contains(id) { return true }
        if id == Self.claudeProviderID, cliInstallCheck(id) { return true }
        return false
    }

    /// Eligible successors for `limited` in catalog / "Other connections" order, excluding `limited` itself.
    func handoverSuccessorChoices(for limited: LimitedProvider) -> [HandoverSuccessor] {
        ProviderCatalog.entries.compactMap { entry in
            guard entry.id != limited.providerID else { return nil }
            return handoverSuccessor(for: entry.id, excluding: limited)
        }
    }

    /// Eligible successor sections for `limited` in catalog order, each listing that provider's models in the same
    /// order as the command bar's model menu, independent of live Codex sign-in or network state.
    func handoverSuccessorSections(for limited: LimitedProvider) -> [HandoverSuccessorSection] {
        let configuredProvider = handoverSuccessorID(for: limited)
        let configuredModel = handoverSuccessorModelID(for: limited)

        return ProviderCatalog.entries.compactMap { entry in
            guard entry.id != limited.providerID, isEligibleHandoverSuccessor(entry.id) else { return nil }
            let title = handoverProviderDisplayName(for: entry.id)

            if entry.id == Self.claudeProviderID {
                let choices = ModelChoice.claude.compactMap {
                    handoverSuccessor(for: Self.claudeProviderID, modelID: $0.id, excluding: limited)
                }
                guard !choices.isEmpty else { return nil }
                return HandoverSuccessorSection(id: entry.id, title: title, choices: choices)
            }

            guard let preset = ModelPreset.preset(id: entry.id) else { return nil }
            var extra: [String] = []
            let lastID = ModelChoice.apiID(preset: preset, model: lastModel(for: preset))
            extra.append(lastID)
            if configuredProvider == preset.id, !configuredModel.isEmpty {
                extra.append(configuredModel)
            }
            // Only what can be saved: another choice would leave no one chosen.
            let modelChoices = ModelChoice.choices(for: preset, including: extra)
                .filter { !Self.validatedHandoverModel($0.id, for: preset.id).isEmpty }
            let successors: [HandoverSuccessor]
            if modelChoices.isEmpty {
                // Connection without suggested models and without a saved model yet: keep one entry as before.
                successors = handoverSuccessor(for: preset.id, modelID: "", excluding: limited).map { [$0] } ?? []
            } else {
                successors = modelChoices.compactMap {
                    handoverSuccessor(for: preset.id, modelID: $0.id, excluding: limited)
                }
            }
            guard !successors.isEmpty else { return nil }
            return HandoverSuccessorSection(id: entry.id, title: title, choices: successors)
        }
    }

    /// Name of the removed/hidden successor saved for `limited`, or nil when none is saved or it is still available.
    func handoverRemovedSuccessorName(for limited: LimitedProvider) -> String? {
        let id = handoverSuccessorID(for: limited)
        guard !id.isEmpty, id != limited.providerID else { return nil }
        guard handoverSuccessor(for: id, excluding: limited) == nil else { return nil }
        return handoverProviderDisplayName(for: id)
    }

    /// True when `.auto` was demoted to `.ask` because this successor's destination address changed
    /// (or while `.auto` still holds a mismatched binding).
    func handoverAutoAddressChanged(for limited: LimitedProvider) -> Bool {
        if handoverAddressChangedNotices.contains(limited.rawValue) { return true }
        guard handoverMode == .auto,
              let successor = handoverSuccessor(for: handoverSuccessorID(for: limited), excluding: limited),
              let currentBinding = handoverAddressBinding(for: successor.providerID) else { return false }
        return handoverAutoApprovedAddresses[limited.rawValue] != currentBinding
    }

    /// Policy delivered to `AgentController.handoverPolicy`. Any uncertainty, removed successor, missing binding, or
    /// changed destination forces `.ask` (or `successor: nil`), never `.auto`.
    func handoverPolicy(for limited: LimitedProvider) -> HandoverPolicy {
        let successor = handoverSuccessor(for: handoverSuccessorID(for: limited), excluding: limited)
        guard let successor else {
            return HandoverPolicy(mode: handoverMode == .stop ? .stop : .ask, successor: nil, autoDemotedToAsk: false)
        }
        if handoverMode == .auto {
            guard let approved = handoverAutoApprovedAddresses[limited.rawValue],
                  !approved.isEmpty,
                  approved == handoverAddressBinding(for: successor.providerID) else {
                return HandoverPolicy(mode: .ask, successor: successor, autoDemotedToAsk: true)
            }
        }
        let demoted = handoverMode == .ask && (handoverDemotedOnLoad.contains(limited.rawValue)
            || handoverAddressChangedNotices.contains(limited.rawValue))
        return HandoverPolicy(mode: handoverMode, successor: successor, autoDemotedToAsk: demoted)
    }

    // MARK: List of connections

    /// Claude Code or a preset Glide runs through its own backend: what the list of connections can hold.
    static func isKnownProvider(_ id: String) -> Bool {
        id == claudeProviderID || ModelPreset.preset(id: id).map { $0.backend != .claudeCode } == true
    }

    /// Whether AI runs on this provider now: such a provider is never hidden.
    func isActiveProvider(_ id: String) -> Bool { isAIActivated && providerID == id }

    /// Hides an inactive provider from the list of connections and both bars, until it is restored, saved or
    /// activated. Keys, addresses, models and sessions stay. False, changing nothing, for an unknown provider,
    /// the active one and one a running task uses.
    @discardableResult
    func hideProvider(_ id: String) -> Bool {
        guard Self.isKnownProvider(id), !isActiveProvider(id), !isConnectionInUse(id) else { return false }
        if !hiddenProviders.contains(id) { hiddenProviders.insert(id) }
        // Hiding a configured successor drops its `.auto` approval permanently so restoring never silently re-enables auto.
        demoteHandoverAutoToAskIfMatches(providerID: id, addressChanged: false)
        return true
    }

    /// Whether the provider is hidden (`hideProvider`); never the active one.
    func isProviderHidden(_ id: String) -> Bool { hiddenProviders.contains(id) && !isActiveProvider(id) }

    /// Records that the user saved or activated the provider's configuration, and shows it again if hidden.
    /// Not for browsing, a draft's model, a failed check or a discarded draft.
    func markProviderSaved(_ id: String) {
        guard Self.isKnownProvider(id) else { return }
        if !savedProviders.contains(id) { savedProviders.insert(id) }
        if hiddenProviders.contains(id) { hiddenProviders.remove(id) }
    }

    /// Shows a hidden provider again, without activating it or recording a save.
    func restoreProvider(_ id: String) {
        if hiddenProviders.contains(id) { hiddenProviders.remove(id) }
    }

    /// Fires (on the main actor, after the new value is stored) when what the list of connections and the bars'
    /// menus show may change without a model or key change: hiding, saving, remembered models and Claude Code's path.
    var providerListChanges: AnyPublisher<Void, Never> {
        Publishers.MergeMany(
            $hiddenProviders.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $savedProviders.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $providerModels.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            $claudePath.dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .eraseToAnyPublisher()
    }

    /// The base URL the user entered for a preset that allows one; nil = the preset's own. Read with
    /// `parseStoredBaseURL`, so an address saved before the stricter `parseBaseURL` keeps its server.
    func customBaseURL(for preset: ModelPreset) -> URL? {
        guard preset.allowsCustomBaseURL else { return nil }
        return Self.parseStoredBaseURL(providerBaseURLs[preset.id] ?? "")
    }

    /// Whether a running task uses the provider's connection: its address can't change until the task ends.
    var isConnectionInUse: @MainActor (String) -> Bool = { _ in false }

    /// Stores (or, when empty, clears) the base URL of a preset. Returns false, changing nothing, for a new
    /// address `parseBaseURL` refuses (a user name, password, query or fragment, or not http(s)) and while a
    /// running task uses the provider. The address already stored is accepted as it is, never rewritten.
    @discardableResult
    func setBaseURL(_ text: String, for preset: ModelPreset) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (providerBaseURLs[preset.id] ?? "") != trimmed else { return true }
        guard trimmed.isEmpty || Self.parseBaseURL(trimmed) != nil else { return false }
        guard !isConnectionInUse(preset.id) else { return false }
        if trimmed.isEmpty { providerBaseURLs.removeValue(forKey: preset.id) } else { providerBaseURLs[preset.id] = trimmed }
        demoteHandoverAutoToAskIfMatches(providerID: preset.id, addressChanged: true)
        return true
    }

    /// The URL requests go to: the user's base URL, else the preset's.
    func baseURL(for preset: ModelPreset) -> URL { customBaseURL(for: preset) ?? preset.baseURL }

    /// The generic presets ship with a placeholder URL (api.example.com): they need the user's.
    func needsBaseURL(_ preset: ModelPreset) -> Bool {
        (preset == .custom || preset == .customOpenAI) && customBaseURL(for: preset) == nil
    }

    func imageMode(for preset: ModelPreset) -> ProviderImageMode {
        ProviderImageMode(rawValue: providerImageModes[preset.id] ?? "") ?? .automatic
    }

    func setImageMode(_ mode: ProviderImageMode, for preset: ModelPreset) {
        if mode == .automatic { providerImageModes.removeValue(forKey: preset.id) } else { providerImageModes[preset.id] = mode.rawValue }
    }

    /// Whether requests to this provider (at its effective base URL) need an API key. False for Ollama,
    /// LM Studio and OpenAI-compatible servers on this Mac or the local network.
    func requiresAPIKey(_ preset: ModelPreset) -> Bool {
        preset.makeConfig(model: "m", systemPrompt: "", baseURL: baseURL(for: preset)).requiresAPIKey
    }

    /// A configuration for an API model id ("<preset>/<model>"), with Glide's system prompt, the user's
    /// base URL and screenshot choice for that provider, and `apiKey`. nil for Claude Code models.
    /// `baseURLOverride` (debug modes' `--base-url`) wins over the saved base URL; those modes then pass
    /// only a key from the environment, never a saved one.
    func apiModelConfig(for modelID: String, apiKey: String, baseURLOverride: URL? = nil) -> HTTPModelConfig? {
        guard let preset = ModelChoice.apiPreset(for: modelID) else { return nil }
        var config = preset.agentConfig(model: ModelChoice.apiModel(for: modelID), apiKey: apiKey,
                                        customInstructions: customInstructions,
                                        baseURL: baseURLOverride ?? customBaseURL(for: preset))
        switch imageMode(for: preset) {
        case .automatic: break
        case .always: config.sendsImages = true
        case .never: config.sendsImages = false
        }
        // Codex takes the level picked for the model; a model without catalog levels keeps the preset's.
        if preset.backend == .codex {
            let level = reasoningEffort(for: modelID)
            if !level.isEmpty { config.reasoningEffort = level }
        }
        return config
    }

    /// What keeps an API provider from working, as a sentence for the user, or nil when it's ready.
    /// Checks only local state (base URL, key, model); never the network.
    func providerSetupProblem(_ preset: ModelPreset, model: String, hasKey: Bool,
                              menubarHint: Bool = false, includeSettingsLocation: Bool = true) -> String? {
        func format(_ key: String, _ arg: String) -> String {
            if !includeSettingsLocation {
                return L10n.format(key + "_short", arg)
            }
            guard menubarHint else { return L10n.format(key, arg) }
            let base = L10n.format(key + "_short", arg)
            let stripped = base.hasSuffix(".") ? String(base.dropLast()) : base
            return stripped + " " + L10n.tr("app.hint.in_settings_menubar")
        }
        if needsBaseURL(preset) {
            return format("provider.setup.needs_base_url", preset.localizedTitle)
        }
        let name = preset.makeConfig(model: model, systemPrompt: "", baseURL: baseURL(for: preset)).providerName
        if requiresAPIKey(preset) && !hasKey {
            return format("provider.setup.needs_api_key", name)
        }
        if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return format("provider.setup.needs_model", name)
        }
        return nil
    }

    /// A base URL as typed: what the UI validates, `commitIssue` checks before the key is written and
    /// `setBaseURL` requires. Like `parseStoredBaseURL`, but nil when the address carries anything beyond
    /// scheme, host, port and path: a user name or password, a query or a fragment (even an empty one). Those
    /// may hold a secret that would sit in the preferences and in logs, and an API base URL never needs them:
    /// requests are built by appending to the address (`HTTPModelWire`), so a query or fragment there would
    /// end up in front of the API path instead of reaching the server as a query.
    nonisolated static func parseBaseURL(_ text: String) -> URL? {
        guard let url = parseStoredBaseURL(text),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil,
              parts.percentEncodedQuery == nil, parts.percentEncodedFragment == nil else { return nil }
        return url
    }

    /// How a saved base URL is read. Accepts "host:port/path" too: adds http:// for this Mac, the local
    /// network (the hosts `isLocalNetwork` accepts) and bare host names ("macmini:11434"), where self-hosted
    /// servers speak plain http, and https:// otherwise. nil if not http(s). Unlike `parseBaseURL` it keeps
    /// credentials, a query and a fragment, so an address saved before that check still goes to its server
    /// (no fallback to the preset's URL, no rewrite). Only for reading `providerBaseURLs`.
    nonisolated static func parseStoredBaseURL(_ text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            let provisional = URL(string: "http://" + trimmed)
            let host = provisional?.host ?? ""
            let plain = (provisional.map(isLocalNetwork) ?? false) || (!host.isEmpty && !host.contains("."))
            trimmed = (plain ? "http://" : "https://") + trimmed
        }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Whether `url` points at this Mac (the same hosts as `HTTPModelConfig`'s loopback check).
    nonisolated static func isLoopback(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" || host.hasSuffix(".localhost")
    }

    /// Whether `url` points at this Mac or the local network (`*.local`, `*.lan`, `*.home.arpa`, private
    /// IPv4 ranges): exactly the hosts where an OpenAI-compatible server needs no key, so the two never disagree.
    nonisolated static func isLocalNetwork(_ url: URL) -> Bool {
        !HTTPModelConfig(backend: .openAI, baseURL: url, model: "", systemPrompt: "").requiresAPIKey
    }

    private func rememberModel(_ id: String) {
        let key = ModelChoice.apiPreset(for: id)?.id ?? Self.claudeProviderID
        let value = key == Self.claudeProviderID ? id : ModelChoice.apiModel(for: id)
        if providerModels[key] != value { providerModels[key] = value }
    }

    private enum Keys {
        static let model = "model"
        static let baseURLs = "providerBaseURLs"
        static let imageModes = "providerImageModes"
        static let providerModels = "providerModels"
        static let effort = "effort"
        static let codexEfforts = "codexEffortByModel"
        static let mouseSpeed = "mouseSpeed"
        static let screenshotPolicy = "screenshotPolicy"
        static let screenshotWidth = "screenshotWidth"
        static let maxSteps = "maxStepsPerTask"
        static let custom = "customInstructions"
        static let claudePath = "claudePath"
        static let voiceLocale = "voiceLocale"
        static let voiceInputDeviceUID = "voiceInputDeviceUID"
        static let voiceInputDeviceName = "voiceInputDeviceName"
        static let pushToTalk = "pushToTalk"
        static let hybridBar = "hybridCommandBar"
        static let voiceCommitMode = "voiceCommitMode"
        static let voicePause = "voiceCommitPause"
        static let voiceAccuracy = "voiceAccuracy"
        static let localPushToTalk = "localPushToTalk"
        static let commandAliases = "commandAliases"
        static let speak = "speakReplies"
        static let hotKey = "hotKey"
        static let conversationHotKey = "conversationHotKey"
        static let astraClipHotKey = "astraClipHotKey"
        static let astraClipConsent = "astraClipConsent"
        static let keepAnnotations = "keepAnnotations"
        static let dismissOnMouseMove = "dismissAnnotationsOnMouseMove"
        static let appearance = "appearanceStyle"
        static let pauseOnInput = "pauseOnUserInput"
        static let instantCommands = "instantCommands"
        static let onboarded = "hasCompletedOnboarding"
        static let interfaceLanguage = "interfaceLanguage"
    }

    /// Keys of the list of connections (0.6.0), outside `Keys` like `ActivationKeys`.
    private enum ProviderListKeys {
        static let hidden = "providerList.hidden"
        static let saved = "providerList.saved"
        static let usedBefore = "providerList.usedBefore"
    }

    /// Keys added in 0.6.0, kept outside `Keys` so pre-rename key parity checks remain exact.
    private enum ActivationKeys {
        static let aiActivationState = "aiActivationState"
        static let aiMigrationDone = "migration.aiActivationState.v060"
    }

    /// Retired preference key from the removed "Show Me / Do It For Me" mode split, read once for safety migration.
    private enum LegacyWorkModeKeys {
        static let workMode = "workMode"
        static let doForMeRawValue = "doForMe"
    }

    /// Keys of speech recipients' consent (0.6.0 stable), outside `Keys` like `ActivationKeys`. Never rename them.
    private enum SpeechConsentKeys {
        /// The answer for Apple Speech, an `AppleSpeechConsent` raw value.
        static let appleSpeech = "appleSpeechConsent"
    }

    /// Key of the built-in commands turned off (0.6.0 stable), outside `Keys` like `SpeechConsentKeys`. Never rename it.
    private enum CommandKeys {
        /// A sorted list of `CommandFamily` raw values.
        static let disabled = "disabledBuiltinCommands"
    }

    /// Keys of the interpretation of requests for the Shelf (0.6.0 stable), outside `Keys` like `SpeechConsentKeys`. Never
    /// rename them.
    private enum InterpretationKeys {
        static let enabled = "modelInterpretsCommands"
        static let noticeSeen = "notice.shelfInterpretation.v060"
    }

    /// Keys of updates (0.6.0 stable), outside `Keys` like `SpeechConsentKeys`. Never rename them.
    private enum UpdateKeys {
        static let checks = "checksForUpdates"
    }

    /// Keys of action confirmation preferences (0.6.0 stable), outside `Keys` like `SpeechConsentKeys`. Never rename them.
    private enum ConfirmationKeys {
        static let confirmEveryChange = "confirmEveryChange"
        static let migratedLegacyWorkMode = "migration.legacyWorkModeToConfirmEveryChange.v060"
    }

    /// Key of the apps without screenshots, outside `Keys` like `SpeechConsentKeys`. Never rename it.
    private enum ScreenshotAppsKeys {
        /// `AppsWithoutScreenshots.saved`.
        static let names = "appsWithoutScreenshots"
    }

    /// Removed after a verified list write, so it isn't a permanent key in ControlledSettings.
    nonisolated static let taskAppsBlockedKey = "mcpTaskAppsBlocked"

    /// Key of the consents of agents connected over MCP (Preview 11), outside `Keys` like `SpeechConsentKeys`. Never rename it.
    private enum MCPKeys {
        static let blocked = "mcpAccessBlocked"
    }

    /// Keys of one-time Anthropic model migrations (0.6.0 stable), outside `Keys` so pre-rename key parity checks remain exact.
    private enum AnthropicModelMigrationKeys {
        static let migrated55To56 = "migration.anthropicModels55To56.v060"
    }

    /// Keys of the seven-step onboarding and update detection (Preview 9), outside `Keys` for pre-rename parity.
    /// Controlled keys: never removed, only set to terminal values (`""` / `false`).
    private enum OnboardingKeys {
        static let outcome = "onboardingOutcome"
        static let currentStep = "onboardingCurrentStep"
        static let aiDraftProvider = "onboardingAIDraftProvider"
        static let updatedIncomplete = "onboardingUpdatedIncomplete"
        static let lastLaunchedVersion = "lastLaunchedAppVersion"
        static let screenRelaunchAttempted = "onboardingScreenRelaunchAttempted"
    }

    /// Keys of per-permission "Not now" snooze day stamps (Preview 9). Controlled keys: never removed.
    private enum PermissionReminderKeys {
        static let snoozedDayScreen = "permissionReminderSnoozedDayScreen"
        static let snoozedDayClicking = "permissionReminderSnoozedDayClicking"
        static let snoozedDayAppControl = "permissionReminderSnoozedDayAppControl"
    }

    /// Keys of plan-limit handover preferences (Preview 10), outside `Keys` for pre-rename parity.
    /// Controlled keys: never removed, only set to final values (`""` for no successor).
    private enum HandoverKeys {
        static let mode = "handoverMode"
        static let claudeSuccessor = "handoverClaudeSuccessor"
        static let codexSuccessor = "handoverCodexSuccessor"
        static let claudeSuccessorModel = "handoverClaudeSuccessorModel"
        static let codexSuccessorModel = "handoverCodexSuccessorModel"
        static let autoApprovedAddresses = "handoverAutoApprovedAddresses"
    }
}

// MARK: - What the start check knows about these settings

extension AppSettings {
    /// Every key above, for `ControlledSettings`. `SettingsGuardTests` fails when one is missing here.
    nonisolated static let savedKeys: [String] = [
        Keys.model, Keys.baseURLs, Keys.imageModes, Keys.providerModels, Keys.effort, Keys.codexEfforts, Keys.mouseSpeed,
        Keys.screenshotPolicy, Keys.screenshotWidth, Keys.maxSteps, Keys.custom, Keys.claudePath, Keys.voiceLocale,
        Keys.voiceInputDeviceUID, Keys.voiceInputDeviceName, Keys.pushToTalk, Keys.hybridBar, Keys.voiceCommitMode,
        Keys.voicePause, Keys.voiceAccuracy, Keys.localPushToTalk, Keys.commandAliases, Keys.speak, Keys.hotKey,
        Keys.conversationHotKey, Keys.astraClipHotKey, Keys.astraClipConsent, Keys.keepAnnotations, Keys.dismissOnMouseMove,
        Keys.appearance, Keys.pauseOnInput, Keys.instantCommands, Keys.onboarded, Keys.interfaceLanguage,
        ProviderListKeys.hidden, ProviderListKeys.saved, ProviderListKeys.usedBefore,
        ActivationKeys.aiActivationState, ActivationKeys.aiMigrationDone,
        LegacyWorkModeKeys.workMode,
        SpeechConsentKeys.appleSpeech,
        CommandKeys.disabled,
        InterpretationKeys.enabled, InterpretationKeys.noticeSeen,
        UpdateKeys.checks,
        ConfirmationKeys.confirmEveryChange, ConfirmationKeys.migratedLegacyWorkMode,
        AnthropicModelMigrationKeys.migrated55To56,
        OnboardingKeys.outcome, OnboardingKeys.currentStep, OnboardingKeys.aiDraftProvider,
        OnboardingKeys.updatedIncomplete, OnboardingKeys.lastLaunchedVersion, OnboardingKeys.screenRelaunchAttempted,
        PermissionReminderKeys.snoozedDayScreen, PermissionReminderKeys.snoozedDayClicking,
        PermissionReminderKeys.snoozedDayAppControl,
        HandoverKeys.mode, HandoverKeys.claudeSuccessor, HandoverKeys.codexSuccessor,
        HandoverKeys.claudeSuccessorModel, HandoverKeys.codexSuccessorModel,
        HandoverKeys.autoApprovedAddresses,
        MCPKeys.blocked,
        ScreenshotAppsKeys.names,
    ]

    /// The eight privacy settings of Preview 9, 10 & 11 in their stricter form, as saved values: what new settings start
    /// with after unreadable ones. Consents are not given, and handover asks before switching. With them the apps without
    /// screenshots: which they were is unknown, so there are no pictures until the user confirms a list.
    nonisolated static var strictPrivacy: [String: Any] {
        [
            Keys.astraClipConsent: false,
            SpeechConsentKeys.appleSpeech: AppleSpeechConsent.undecided.rawValue,
            // For every provider at once: each one's own choice counts only when this isn't "never".
            Keys.screenshotPolicy: ScreenshotPolicy.never.rawValue,
            InterpretationKeys.enabled: false,
            ConfirmationKeys.confirmEveryChange: true,
            // Speech without Apple, together with the engine it uses.
            Keys.localPushToTalk: true,
            Keys.voiceAccuracy: VoiceAccuracy.parakeetV3.rawValue,
            HandoverKeys.mode: HandoverMode.ask.rawValue,
            MCPKeys.blocked: true,
            ScreenshotAppsKeys.names: AppsWithoutScreenshots.unknown,
        ]
    }
}
