import AppKit
import SwiftUI
import GlideCore

// MARK: - Step 3: AI

/// The five top-level AI choices in Step 3 of the setup wizard, matching the accepted mockup.
enum OnboardingAICategory: String, CaseIterable, Identifiable, Sendable {
    case chatgpt
    case claude
    case opencode
    case apiKey
    case local

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .chatgpt: return "bubble.left"
        case .claude: return "sparkle"
        case .opencode: return "chevron.left.forwardslash.chevron.right"
        case .apiKey: return "key"
        case .local: return "laptopcomputer"
        }
    }

    var titleKey: String { "onboarding.ai.category.\(rawValue).title" }
    var subtitleKey: String { "onboarding.ai.category.\(rawValue).subtitle" }

    /// Presets shown in the "API key" service dropdown.
    static var apiKeyPresets: [ModelPreset] {
        ModelPreset.all.filter { $0.backend != .codex && $0.backend != .openCode && !$0.isLocal }
    }

    /// Presets shown in the "Model on this Mac" toggle.
    static var localPresets: [ModelPreset] {
        ModelPreset.all.filter(\.isLocal)
    }

    /// Maps any Hyperglide provider tag (`"claude"` or a `ModelPreset.id`) to its category.
    @MainActor
    static func category(for providerTag: String) -> OnboardingAICategory? {
        guard !providerTag.isEmpty else { return nil }
        if providerTag == AppSettings.claudeProviderID { return .claude }
        guard let preset = ModelPreset.preset(id: providerTag) else { return nil }
        if preset.backend == .codex { return .chatgpt }
        if preset.backend == .openCode { return .opencode }
        if preset.isLocal { return .local }
        return .apiKey
    }

    /// Default provider tag selected when clicking a category row.
    @MainActor
    func defaultProviderTag(preferring current: String, active: String) -> String {
        switch self {
        case .chatgpt:
            return ModelPreset.codex.id
        case .claude:
            return AppSettings.claudeProviderID
        case .opencode:
            return ModelPreset.opencode.id
        case .apiKey:
            if Self.category(for: current) == .apiKey { return current }
            if Self.category(for: active) == .apiKey { return active }
            return ModelPreset.openai.id
        case .local:
            if Self.category(for: current) == .local { return current }
            if Self.category(for: active) == .local { return active }
            return ModelPreset.ollama.id
        }
    }
}

/// Step 3 of 7: choose which AI to work with (or skip for now).
struct OnboardingAIStepView: View {
    @ObservedObject var flow: OnboardingFlowState
    @ObservedObject var settings: AppSettings
    @ObservedObject var draftSettings: AppSettings
    @ObservedObject var keys: APIKeyStore
    @ObservedObject var claude: UIClaudeStatusModel
    @ObservedObject var providerState: UIProviderSetupState

    @State private var showClaudeInstall = false
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectedCategory: OnboardingAICategory? {
        OnboardingAICategory.category(for: flow.selectedProviderTag)
    }

    var body: some View {
        let _ = OnboardingRedraws.count()
        VStack(alignment: .leading, spacing: 14) {
            aiScene
                .padding(.bottom, 2)
            OnboardingHeading(
                page: .ai,
                title: l10n.tr("onboarding.ai.step.title"),
                detail: l10n.tr("onboarding.ai.step.detail")
            )
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(OnboardingAICategory.allCases.enumerated()), id: \.element.id) { index, category in
                    if index > 0 {
                        Rectangle().fill(SettingsTheme.hairline).frame(height: 1)
                    }
                    categoryRow(category)
                }
            }
            .background(SettingsCardBackground())
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .onMoveCommand(perform: moveCategory)

            if let saveError = flow.saveError {
                SettingsFieldError(saveError)
                    .padding(.horizontal, 2)
            }

            Text(privacyFootnote)
                .font(.system(size: 12))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
    }

    /// Top visual preview matching the mockup: desktop wallpaper, mini menu bar, orb, prompt pill, and reply pill.
    private var aiScene: some View {
        GeometryReader { geometry in
            let scale = min(1.0, geometry.size.width / 504.0)
            ZStack(alignment: .topLeading) {
                AppearanceWallpaper(colors: settings.appearance.colors)
                MenuBarSample(scale: 0.78 * scale)
                    .frame(width: geometry.size.width, height: 27)
                OrbView(style: settings.appearance, state: .idle, size: 56)
                    .position(x: 82 * scale, y: 112)
                Text(l10n.tr("onboarding.ai.scene.prompt"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.uiOnAccent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(Color.uiAccent)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, 45)
                    .padding(.trailing, max(20, 92 * scale))
                Text(l10n.tr("onboarding.ai.scene.reply"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(SettingsTheme.ink)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(OrbSurfaceFill(shape: RoundedRectangle(cornerRadius: 13, style: .continuous)))
                    .offset(x: 136 * scale, y: 104)
            }
        }
        .frame(height: 168)
        .environment(\.colorScheme, .dark)
        .environment(\.look, settings.appearance)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.07)))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(l10n.tr("onboarding.ai.step.title"))
    }

    @ViewBuilder
    private func categoryRow(_ category: OnboardingAICategory) -> some View {
        let isSelected = selectedCategory == category
        VStack(alignment: .leading, spacing: 0) {
            OnboardingAIRadioButton(
                title: l10n.tr(category.titleKey),
                subtitle: l10n.tr(category.subtitleKey),
                symbol: category.symbol,
                isSelected: isSelected
            ) {
                select(category)
            }
            if isSelected {
                categoryDetail(category)
                    .padding(.leading, 46)
                    .padding(.trailing, 14)
                    .padding(.bottom, 12)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -4)))
            }
        }
    }

    @ViewBuilder
    private func categoryDetail(_ category: OnboardingAICategory) -> some View {
        switch category {
        case .chatgpt:
            if let preset = draftSettings.apiPreset, preset.id == ModelPreset.codex.id {
                VStack(alignment: .leading, spacing: 8) {
                    UIProviderSetup(
                        preset: preset,
                        settings: draftSettings,
                        keys: keys,
                        state: providerState,
                        compact: true,
                        onUseOpenAIAPI: { flow.selectProvider(ModelPreset.openai.id) }
                    )
                }
            }
        case .claude:
            claudeDetail
        case .opencode:
            if let preset = draftSettings.apiPreset, preset.id == ModelPreset.opencode.id {
                VStack(alignment: .leading, spacing: 8) {
                    UIProviderSetup(
                        preset: preset,
                        settings: draftSettings,
                        keys: keys,
                        state: providerState,
                        compact: true
                    )
                }
            }
        case .apiKey:
            apiKeyDetail
        case .local:
            localDetail
        }
    }

    @ViewBuilder
    private var claudeDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            if claude.isChecking {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(l10n.tr("settings.claude.checking"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SettingsTheme.ink)
                }
            } else if claude.isReady, let status = claude.currentStatus {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text(UIClaudeStatusModel.displayVersion(status).map {
                        l10n.format("onboarding.claude.ready_version", $0)
                    } ?? l10n.tr("onboarding.claude.ready"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SettingsTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                let missing = claude.currentStatus.map { !$0.isInstalled } ?? false
                Text(l10n.tr(missing ? "onboarding.ai.claude.missing" : "onboarding.claude.signin_hint"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                DisclosureGroup(l10n.tr("onboarding.ai.claude.how_to_install"), isExpanded: $showClaudeInstall) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(l10n.tr("onboarding.ai.claude.install_detail"))
                            .font(.system(size: 12))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        UICommandSnippet(command: "curl -fsSL https://claude.ai/install.sh | bash")
                        UICommandSnippet(command: "claude")
                    }
                    .padding(.top, 4)
                }
                .font(.system(size: 12.5, weight: .medium))
                .tint(Color.uiSoft)

                Button(l10n.tr("onboarding.recheck")) {
                    claude.recheckAsked()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(claude.isChecking)

                if let detail = claude.currentStatus?.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var apiKeyDetail: some View {
        let presets = OnboardingAICategory.apiKeyPresets
        let activeID = presets.contains { $0.id == flow.selectedProviderTag } ? flow.selectedProviderTag : ModelPreset.openai.id
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(l10n.tr("onboarding.ai.service")) {
                Picker(l10n.tr("onboarding.ai.service"), selection: Binding(
                    get: { activeID },
                    set: { flow.selectProvider($0) }
                )) {
                    ForEach(presets) { preset in
                        Text(preset.localizedTitle).tag(preset.id)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if let preset = draftSettings.apiPreset, preset.id == activeID {
                UIProviderSetup(
                    preset: preset,
                    settings: draftSettings,
                    keys: keys,
                    state: providerState,
                    compact: true
                )
            }
        }
    }

    @ViewBuilder
    private var localDetail: some View {
        let presets = OnboardingAICategory.localPresets
        let activeID = presets.contains { $0.id == flow.selectedProviderTag } ? flow.selectedProviderTag : ModelPreset.ollama.id
        VStack(alignment: .leading, spacing: 8) {
            Picker(l10n.tr("onboarding.ai.service"), selection: Binding(
                get: { activeID },
                set: { flow.selectProvider($0) }
            )) {
                ForEach(presets) { preset in
                    Text(preset.localizedTitle).tag(preset.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()

            if let preset = draftSettings.apiPreset, preset.id == activeID {
                UIProviderSetup(
                    preset: preset,
                    settings: draftSettings,
                    keys: keys,
                    state: providerState,
                    compact: true
                )
            }
        }
    }

    private var privacyFootnote: String {
        if !flow.selectedProviderTag.isEmpty,
           flow.selectedProviderTag != AppSettings.claudeProviderID,
           let preset = draftSettings.apiPreset,
           preset.id == flow.selectedProviderTag {
            return draftSettings.privacyNote(for: preset)
        }
        return l10n.tr("onboarding.ai.privacy.general")
    }

    private func select(_ category: OnboardingAICategory) {
        let tag = category.defaultProviderTag(
            preferring: flow.selectedProviderTag,
            active: settings.isAIActivated ? settings.providerID : ""
        )
        withAnimation(reduceMotion ? nil : AppearanceMotion.choice) {
            flow.selectProvider(tag)
        }
    }

    private func moveCategory(_ direction: MoveCommandDirection) {
        let categories = OnboardingAICategory.allCases
        let delta: Int = switch direction {
        case .up, .left: -1
        case .down, .right: 1
        @unknown default: 0
        }
        guard delta != 0 else { return }
        if let current = selectedCategory, let index = categories.firstIndex(of: current) {
            let next = (index + delta + categories.count) % categories.count
            select(categories[next])
        } else {
            select(delta > 0 ? categories[0] : categories[categories.count - 1])
        }
    }
}

private struct OnboardingAIRadioButton: View {
    let title: String
    let subtitle: String
    let symbol: String
    let isSelected: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    if isSelected {
                        Circle()
                            .fill(Color.uiAccent)
                            .frame(width: 16, height: 16)
                        Circle()
                            .fill(Color.uiOnAccent)
                            .frame(width: 6, height: 6)
                    } else {
                        Circle()
                            .strokeBorder(Color.white.opacity(0.4), lineWidth: 1.5)
                            .frame(width: 16, height: 16)
                    }
                }
                .accessibilityHidden(true)

                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .frame(width: 20, alignment: .center)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)

                Spacer(minLength: 8)

                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .frame(height: 45)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovered ? SettingsTheme.rowHover : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(subtitle)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, action)
    }
}
