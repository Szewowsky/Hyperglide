import SwiftUI
import GlideCore

/// What the API key field says about the saved or staged key, and what can be done about it. Never holds the key.
struct APIKeyFieldDisplay: Equatable {
    enum Action: Equatable {
        case tryAgain
        /// Allow the saved key for the address entered now.
        case allowAddress
        case remove
        /// Clear the typed draft key without touching the Keychain.
        case clearDraft
        /// Withdraw a staged removal or address consent without touching the Keychain.
        case undoDecision

        var title: String {
            switch self {
            case .tryAgain: return L10n.tr("provider.key.try_again")
            case .allowAddress: return L10n.tr("provider.key.allow")
            case .remove: return L10n.tr("provider.ui.remove_key")
            case .clearDraft: return L10n.tr("provider.key.clear_draft")
            case .undoDecision: return L10n.tr("provider.key.undo")
            }
        }
    }

    let title: String
    let detail: String
    let symbol: String
    let tone: SettingsBadgeTone
    let actions: [Action]
    /// Shows the fixed mask: there is a saved key, whatever its length. Never shown for a draft key.
    let showsMask: Bool
    let acceptsKey: Bool

    /// - Parameter address: where requests go now; nil until one is entered.
    init(status: APIKeyStatus, presetID: String, address: KeyBinding?, requiresKey: Bool,
         stagedDecision: StagedKeyDecision? = nil, hasKeyDraft: Bool = false) {
        let target = address?.address ?? ""
        if status != .environment, hasKeyDraft {
            title = L10n.tr("provider.key.draft")
            if address == nil {
                detail = L10n.tr("provider.key.no_address")
                (symbol, tone) = ("exclamationmark.triangle.fill", .warning)
            } else {
                let detailKey = if case .otherAddress = status { "provider.key.draft.replace_detail" } else { "provider.key.draft.detail" }
                detail = L10n.format(detailKey, target)
                (symbol, tone) = ("pencil.circle.fill", .accent)
            }
            (actions, showsMask, acceptsKey) = ([.clearDraft], false, true)
            return
        }
        if status != .environment, case .remove = stagedDecision, status != .absent {
            title = L10n.tr("provider.key.remove_staged")
            detail = L10n.tr("provider.key.remove_staged.detail")
            (symbol, tone, actions, showsMask, acceptsKey) = ("trash", .accent, [.undoDecision], false, address != nil)
            return
        }
        if case let .allowAddress(saved, consentedTarget) = stagedDecision,
           case let .otherAddress(current) = status,
           address == consentedTarget, current == saved {
            title = L10n.tr("provider.key.allow_staged")
            detail = L10n.format("provider.key.allow_staged.detail",
                                 saved?.address ?? L10n.tr("provider.key.allow.unknown"),
                                 consentedTarget.address)
            (symbol, tone, actions, showsMask, acceptsKey) = ("checkmark.shield.fill", .accent, [.undoDecision, .remove], true, true)
            return
        }
        switch status {
        case .environment:
            title = L10n.format("provider.ui.env_key", APIKeyStore.environmentVariable(for: presetID))
            detail = L10n.tr("provider.key.environment.detail")
            (symbol, tone, actions, showsMask, acceptsKey) = ("terminal", .neutral, [], false, false)
        case .absent:
            title = L10n.tr(requiresKey ? "provider.key.absent" : "provider.key.absent_optional")
            if address == nil {
                detail = L10n.tr("provider.key.no_address")
            } else if requiresKey {
                detail = L10n.format("provider.key.absent.detail", target)
            } else {
                detail = L10n.tr("provider.ui.key_optional")
            }
            (symbol, tone, actions, showsMask, acceptsKey) = ("key", requiresKey ? .warning : .neutral, [], false, address != nil)
        case .present:
            title = L10n.tr("provider.ui.saved_keychain")
            detail = L10n.format("provider.key.present.detail", target)
            (symbol, tone, actions, showsMask, acceptsKey) = ("checkmark.circle.fill", .positive, [.remove], true, true)
        case .unreadable:
            title = L10n.tr("provider.key.unreadable")
            detail = L10n.tr("provider.key.unreadable.detail")
            (symbol, tone, actions, showsMask, acceptsKey) = ("exclamationmark.triangle.fill", .warning, [.tryAgain, .remove], false, address != nil)
        case let .otherAddress(saved):
            if let saved, address != nil {
                title = L10n.tr("provider.key.other_address")
                detail = L10n.format("provider.key.other_address.detail", saved.address, target)
            } else if address != nil {
                title = L10n.tr("provider.key.unknown_address")
                detail = L10n.format("provider.key.unknown_address.detail", target)
            } else {
                title = L10n.tr("provider.key.other_address")
                detail = L10n.tr("provider.key.no_address")
            }
            (symbol, tone, showsMask, acceptsKey) = ("exclamationmark.shield.fill", .warning, true, address != nil)
            actions = address == nil ? [.remove] : [.allowAddress, .remove]
        }
    }
}

extension APIKeyChange {
    /// Why the key didn't change, for the user; nil when it did.
    var problem: String? {
        switch self {
        case .done: return nil
        case .inUse: return L10n.tr("provider.key.in_use")
        case .noAddress: return L10n.tr("provider.key.no_address")
        case .changedMeanwhile: return L10n.tr("provider.key.changed_meanwhile")
        case .keychainRefused: return L10n.tr("provider.ui.keychain_save_failed")
        }
    }
}

/// The API key of one provider: whether there is one and which address it goes to, a protected field for a new
/// one, and Try again, Remove and "use it with this address" where they apply. A saved key is never shown,
/// not even in part, and can't be copied.
struct APIKeyFieldView: View {
    let preset: ModelPreset
    let address: URL?
    let requiresKey: Bool
    let compact: Bool
    @ObservedObject var keys: APIKeyStore
    @ObservedObject var state: UIProviderSetupState
    /// Kept for source compatibility with `UIProviderSetup`; key changes stage in `state` until Save.
    var commitAddress: @MainActor () -> Bool = { true }
    var currentAddress: @MainActor () -> URL? = { nil }
    var onChanged: @MainActor () -> Void = {}

    /// The pair of addresses a confirmation is about. The consent covers nothing else.
    private struct AddressChange {
        let presetID: String
        let credentialRevision: UInt64
        let saved: KeyBinding?
        let address: URL
        let target: KeyBinding
    }

    /// The key removal confirmation snapshot.
    private struct RemovalTarget {
        let presetID: String
        let credentialRevision: UInt64
    }

    @State private var confirmsRemoval = false
    @State private var removalTarget: RemovalTarget?
    @State private var confirmsAddress = false
    @State private var addressChange: AddressChange?
    @ObservedObject private var l10n = AppLocalization.shared

    private var status: APIKeyStatus { keys.status(for: preset.id, address: address) }

    private var display: APIKeyFieldDisplay {
        APIKeyFieldDisplay(status: status, presetID: preset.id,
                           address: address.flatMap { KeyBinding(provider: preset.id, url: $0) },
                           requiresKey: requiresKey,
                           stagedDecision: state.stagedKeyDecision,
                           hasKeyDraft: !draftIsEmpty)
    }

    private var draftIsEmpty: Bool { state.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let display = self.display
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    heading(display, wraps: false)
                    Spacer(minLength: 8)
                    HStack(spacing: 8) { actionButtons(display) }
                }
                VStack(alignment: .leading, spacing: 8) {
                    heading(display, wraps: true)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { actionButtons(display) }
                        VStack(alignment: .leading, spacing: 6) { actionButtons(display) }
                    }
                }
            }
            Text(display.detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if status != .environment { field(display) }
            if let problem = state.keyChange?.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(l10n.format("provider.a11y.repair_needed", problem))
            }
            if let url = preset.keyHelpURL {
                Link(l10n.tr("provider.ui.get_key"), destination: url)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.uiAccent)
            }
        }
        .padding(compact ? 10 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(compact ? Color.primary.opacity(0.05) : SettingsTheme.well)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(compact ? Color.primary.opacity(0.08) : SettingsTheme.hairline)
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("provider.ui.api_key"))
        .confirmationDialog(l10n.format("provider.key.remove.title", preset.localizedTitle),
                            isPresented: $confirmsRemoval, titleVisibility: .visible,
                            presenting: removalTarget) { target in
            Button(l10n.tr("provider.ui.remove_key"), role: .destructive) { stageRemoval(target) }
            Button(l10n.tr("provider.key.cancel"), role: .cancel) { removalTarget = nil }
        } message: { _ in
            Text(l10n.tr("provider.key.remove.message"))
        }
        .confirmationDialog(l10n.tr("provider.key.allow.title"), isPresented: $confirmsAddress,
                            titleVisibility: .visible, presenting: addressChange) { change in
            Button(l10n.tr("provider.key.allow.confirm")) { allow(change) }
            Button(l10n.tr("provider.key.cancel"), role: .cancel) {}
        } message: { change in
            Text(l10n.format("provider.key.allow.message",
                             change.saved?.address ?? l10n.tr("provider.key.allow.unknown"), change.target.address))
        }
    }

    private func heading(_ display: APIKeyFieldDisplay, wraps: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: display.symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(display.tone.foreground)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(l10n.tr("provider.ui.api_key"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                    if display.showsMask {
                        Text(verbatim: "••••••••")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                Text(display.title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(display.tone.foreground)
            }
            .lineLimit(wraps ? nil : 1)
            .fixedSize(horizontal: !wraps, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityValue(display.tone == .warning ? l10n.tr("provider.a11y.needs_repair") : "")
        }
    }

    private func actionButtons(_ display: APIKeyFieldDisplay) -> some View {
        ForEach(Array(display.actions.enumerated()), id: \.offset) { _, action in
            Group {
                if action == .allowAddress || action == .tryAgain {
                    Button(action.title) { perform(action) }.prominentAccentButton()
                } else {
                    Button(action.title) { perform(action) }.buttonStyle(.bordered)
                }
            }
            .controlSize(.small)
            .fixedSize()
        }
    }

    private func field(_ display: APIKeyFieldDisplay) -> some View {
        SecureField(l10n.tr("provider.ui.api_key"), text: $state.keyDraft, prompt: Text(placeholder(display)))
            .labelsHidden()
            .multilineTextAlignment(.leading)
            .textFieldStyle(.roundedBorder)
            .accessibilityHint(display.detail)
            .disabled(!display.acceptsKey)
    }

    private func placeholder(_ display: APIKeyFieldDisplay) -> String {
        if display.showsMask { return l10n.tr("provider.ui.key_replace_placeholder") }
        return l10n.tr(requiresKey ? "provider.ui.key_paste_placeholder" : "provider.ui.key_optional_placeholder")
    }

    private func perform(_ action: APIKeyFieldDisplay.Action) {
        switch action {
        case .tryAgain:
            state.keyChange = nil
            keys.retry(preset.id)
            onChanged()
            announce()
        case .remove:
            removalTarget = RemovalTarget(presetID: preset.id,
                                          credentialRevision: keys.credentialRevision(for: preset.id))
            confirmsRemoval = true
        case .allowAddress:
            guard case let .otherAddress(saved) = status, let address,
                  let target = KeyBinding(provider: preset.id, url: address) else { return }
            addressChange = AddressChange(presetID: preset.id,
                                          credentialRevision: keys.credentialRevision(for: preset.id),
                                          saved: saved, address: address, target: target)
            confirmsAddress = true
        case .clearDraft:
            state.keyDraft = ""
            state.keyChange = nil
            announce()
        case .undoDecision:
            state.clearStagedKeyDecision()
            state.keyChange = nil
            announce()
        }
    }

    private func stageRemoval(_ target: RemovalTarget) {
        removalTarget = nil
        guard target.presetID == preset.id,
              state.presetID == preset.id,
              keys.credentialRevision(for: preset.id) == target.credentialRevision,
              status != .absent else {
            state.keyChange = .changedMeanwhile
            announce()
            return
        }
        state.stageKeyRemoval()
        announce()
    }

    private func allow(_ change: AddressChange) {
        addressChange = nil
        guard change.presetID == preset.id,
              state.presetID == preset.id,
              keys.credentialRevision(for: preset.id) == change.credentialRevision,
              commitAddress(),
              currentAddress().flatMap({ KeyBinding(provider: preset.id, url: $0) }) == change.target,
              state.stageAddressConsent(saved: change.saved, for: change.address) else {
            state.keyChange = .changedMeanwhile
            announce()
            return
        }
        announce()
    }

    private func announce() {
        AccessibilityNotification.Announcement(state.keyChange?.problem ?? display.title).post()
    }
}
