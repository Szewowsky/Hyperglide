import AppKit
import GlideCore
import SwiftUI

/// The composer's second row, under the field: the model and reasoning-level pills on the left, the
/// microphone and the send button on the right. Native menus (VoiceOver, keyboard navigation, the
/// non-activating panel) in a quiet pill style; the accent only marks the model's icon and the send button.
struct CommandBarComposerToolbar: View {
    @ObservedObject var model: CommandPanelModel
    var voiceMeter: CommandPanelVoiceMeter?
    @ObservedObject private var l10n = AppLocalization.shared

    /// The pills start so their icon lines up with the field's text.
    static let leadingInset: CGFloat = CommandPanelView.textColumnX - 8

    var body: some View {
        VStack(spacing: 0) {
            if let voiceMeter {
                HybridDictation(model: model, meter: voiceMeter)
                    .overlay(alignment: .bottom) { controls }
            } else {
                controls
            }
            if model.showsEffortDial, !model.effortOptions.isEmpty {
                EffortDial(options: model.effortOptions, selected: model.effort, onCommit: model.onSelectEffort)
                    .transition(.opacity)
            }
        }
        .onChange(of: model.modelID) { _, _ in model.showsEffortDial = false }
    }

    private var controls: some View {
        let hybrid = model.usesHybridCard
        let listening = voiceMeter != nil
        return HStack(spacing: hybrid ? 3 : 6) {
            CommandBarModelPill(model: model)
            if !model.effortOptions.isEmpty {
                CommandBarEffortPill(model: model)
                    .transition(.opacity)
            }
            Spacer(minLength: CommandPanelView.controlGap)
            CommandBarSettingsButton(action: model.onSettings)
            if !hybrid || model.showsComposerToolbar {
                Button(action: model.onOpenNotes) {
                    Image(systemName: "bookmark")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(CommandBarPressStyle())
                .accessibilityLabel(l10n.tr("bar.composer.notes_a11y"))
                .inWindowHint(l10n.tr("menu.notes"))
            }
            if hybrid {
                CommandBarDisc(symbol: listening ? "stop.fill" : "mic", size: 34,
                              title: l10n.tr(listening ? "bar.hybrid.disc.stop_a11y" : "bar.hybrid.disc.start_a11y"),
                              hint: listening
                                  ? l10n.tr("bar.hybrid.disc.stop_hint")
                                  : l10n.format("bar.hybrid.disc.start_hint", model.pauseText),
                              showsShortcut: model.showsComposerToolbar && !model.canSend, action: model.onToggleVoice)
                    .padding(.leading, 6)
            } else {
                Button(action: model.onToggleVoice) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            Image(systemName: "mic").font(.system(size: 13))
                            Text(l10n.tr("bar.toolbar.talk_label")).font(.system(size: 12, weight: .medium))
                            Text("⌘D").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(.white.opacity(0.065), in: Capsule())
                        Image(systemName: "mic").frame(width: 26, height: 26)
                    }
                }
                .buttonStyle(CommandBarPressStyle())
                .inWindowHint(l10n.format("bar.composer.talk_help_simple", model.pauseText))
                .accessibilityLabel(l10n.tr("bar.hybrid.disc.start_a11y"))
            }
            if !hybrid || (model.showsComposerToolbar && model.canSend) {
                CommandBarSendButton(enabled: model.canSend && model.checkingModelID == nil) { model.onReturn() }
                    .padding(.leading, hybrid ? 6 : 0)
            }
        }
        .animation(.easeOut(duration: 0.14), value: model.effortOptions)
        .padding(.leading, hybrid ? 14 : Self.leadingInset)
        .padding(.trailing, hybrid ? 16 : CommandPanelView.controlTrailing)
        .frame(height: hybrid ? 52 : CommandBarComposer.toolbarHeight)
        .padding(.bottom, 4)
        // Empty space drags the bar and a click focuses the field, like the rows above.
        .background(CommandPanelDragArea(onClick: { model.onRowClicked() }, onDragStarted: { model.onDragStarted() },
                                         onDragEnded: { model.onDragEnded() }))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("bar.composer.task_options_a11y"))
    }
}

struct CommandBarDisc: View {
    let symbol: String
    let size: CGFloat
    let title: String
    let hint: String
    var showsShortcut = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if showsShortcut {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 8) {
                            HStack(alignment: .center, spacing: 6) {
                                shortcutIcon
                                shortcutKeycap
                            }
                            disc
                        }
                        .fixedSize()
                        HStack(alignment: .center, spacing: 8) {
                            shortcutKeycap
                            disc
                        }
                        .fixedSize()
                        disc
                    }
                } else {
                    disc
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(CommandBarPressStyle())
        .inWindowHint(hint)
        .accessibilityLabel(title)
    }

    private var shortcutIcon: some View {
        Image(systemName: "bubble.left.and.bubble.right")
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    private var shortcutKeycap: some View {
        Text("⌘D")
            .font(.system(size: 10.5, weight: .medium, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.065))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.5)
                    )
            )
            .fixedSize()
    }

    private var disc: some View {
        Image(systemName: symbol)
            .font(.system(size: size * (symbol == "mic" ? 0.45 : 0.31), weight: .medium))
            .foregroundStyle(.black)
            .frame(width: size, height: size)
            .background(Color(white: 0.96), in: Circle())
    }
}

struct CommandBarSettingsButton: View {
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Button(action: action) {
            Image(systemName: "gearshape")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(CommandBarPressStyle())
        .inWindowHint(l10n.tr("bar.toolbar.settings_help"))
        .accessibilityLabel(l10n.tr("menu.settings"))
        .accessibilityHint(l10n.tr("bar.toolbar.settings_help"))
    }
}

/// Clears the visible history and starts a fresh model context (shared by Hybrid and Classic headers).
struct CommandBarNewThreadButton: View {
    let disabled: Bool
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        CommandBarHoverReader { hovered in
            Button(action: action) {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11.5, weight: .medium))
                    Text(l10n.tr("bar.resting.new_thread"))
                        .font(.system(size: 12, weight: .medium))
                        .fixedSize()
                }
                .foregroundStyle(disabled ? AnyShapeStyle(.quaternary) : AnyShapeStyle(hovered ? .primary : .secondary))
                .padding(.horizontal, 7)
                .frame(height: 26)
                .background(Capsule().fill(Color.primary.opacity(hovered && !disabled ? 0.08 : 0)))
                .contentShape(Capsule())
            }
            .buttonStyle(CommandBarPressStyle())
            .disabled(disabled)
        }
        .inWindowHint(l10n.tr(disabled ? "bar.toolbar.new_thread_busy_help" : "bar.toolbar.new_thread_help"))
        .accessibilityLabel(l10n.tr("bar.toolbar.new_thread_a11y"))
        .accessibilityHint(l10n.tr(disabled ? "bar.toolbar.new_thread_busy_help" : "bar.toolbar.new_thread_help"))
    }
}

// MARK: - Pills

/// A pill's look: a hairline capsule with a faint fill that deepens on hover and press.
struct CommandBarPillLabel: View {
    let symbol: String
    let title: String
    var tintsSymbol = false
    let hovered: Bool
    var minimal = false
    var strength: Int?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        HStack(spacing: 5) {
            if let strength {
                HStack(alignment: .bottom, spacing: 1.5) {
                    ForEach(0..<4, id: \.self) { i in
                        Capsule().fill(.white.opacity(i < strength ? 0.78 : 0.22))
                            .frame(width: 2, height: 3 + CGFloat(i) * 2.4)
                    }
                }
                .accessibilityHidden(true)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tintsSymbol ? AnyShapeStyle(Color.uiAccent) : AnyShapeStyle(.secondary))
                    .frame(width: 13)
            }
            if !title.isEmpty {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(hovered ? HierarchicalShapeStyle.primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: minimal ? 118 : 150, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Image(systemName: minimal ? "chevron.down" : "chevron.up.chevron.down")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(.tertiary)
        }
        .padding(.leading, minimal ? 6 : 8)
        .padding(.trailing, minimal ? 5 : 9)
        .frame(height: 26)
        .background(Capsule().fill(Color.primary.opacity(hovered ? (dark ? 0.14 : 0.09) : minimal ? 0 : (dark ? 0.08 : 0.05))))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(minimal ? 0 : (dark ? 0.12 : 0.08)), lineWidth: 0.5))
        .contentShape(Capsule())
    }
}

/// The selected model by its own name ("Sonnet 5.5", "GPT-6.3 Astra"); the menu lists Claude Code and
/// every usable provider (Codex included once installed), then Nowy wątek and Settings.
struct CommandBarModelPill: View {
    @ObservedObject var model: CommandPanelModel
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let choice = ModelChoice.named(model.modelID)
        let modelLabel = l10n.tr("voice.model.a11y")
        let unselected = model.modelID == AppSettings.unselectedModelID
        CommandBarHoverReader { hovered in
            Menu {
                if unselected {
                    Button(l10n.tr("bar.hint.choose_ai")) { model.onOpenAISetup() }
                    Divider()
                }
                let selection = Binding(get: { model.modelID }, set: { model.onSelectModel($0) })
                ForEach(model.modelSections) { section in
                    Section(section.title) {
                        if section.choices.isEmpty {
                            let actionKey = section.offersCodexAccountCheck
                                ? "codex.status.check"
                                : "provider.center.action.configure"
                            Button(l10n.tr(actionKey)) {
                                model.onOpenAISetupTarget(.provider(section.id))
                            }
                            .accessibilityLabel("\(section.title), \(l10n.tr(actionKey))")
                        } else {
                            Picker(section.title, selection: selection) {
                                ForEach(section.choices) { choice in
                                    Text(CommandBarComposer.menuTitle(for: choice)).tag(choice.id)
                                }
                            }
                            .pickerStyle(.inline)
                            .labelsHidden()
                        }
                    }
                }
                if !model.modelSections.isEmpty {
                    Divider()
                }
                Button(l10n.tr("bar.menu.add_provider")) { model.onOpenAISetupTarget(.catalog) }
                Button(l10n.tr("bar.menu.manage_connections")) { model.onOpenAISetupTarget(.connections) }
                Divider()
                Button(l10n.tr("bar.resting.new_thread")) { model.onNewConversation() }
                    .disabled(model.phase.isBusy)
                Button(l10n.tr("bar.error.settings")) { model.onSettings() }
            } label: {
                CommandBarPillLabel(symbol: CommandBarComposer.symbol(for: model.modelID),
                                    title: CommandBarComposer.modelLabel(for: model.modelID),
                                    tintsSymbol: true, hovered: hovered, minimal: model.usesHybridCard)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(modelLabel)
                    .accessibilityValue(choice.displayName)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(modelLabel)
            .accessibilityValue(choice.displayName)
            .accessibilityHint(l10n.tr("bar.composer.model_hint"))
            .accessibilityIdentifier("command-bar-model")
        }
        .inWindowHint(choice.detail)
    }
}

/// The selected model's reasoning level ("Medium"); only shown when Glide can set one for the model.
struct CommandBarEffortPill: View {
    @ObservedObject var model: CommandPanelModel
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let level = model.effort
        let index = EffortDial.resolvedIndex(selected: level, in: model.effortOptions)
        let position = EffortDial.normalizedPosition(forIndex: index, count: model.effortOptions.count)
        CommandBarHoverReader { hovered in
            Button {
                model.showsEffortDial.toggle()
            } label: {
                CommandBarPillLabel(symbol: ReasoningEffortLevel.symbol(level),
                                    title: model.isListening ? "" : ReasoningEffortLevel.label(level),
                                    hovered: hovered || model.showsEffortDial, minimal: model.usesHybridCard,
                                    strength: model.usesHybridCard ? 1 + Int(position * 3) : nil)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel(l10n.tr("effort.dial.a11y_label"))
            .accessibilityValue(ReasoningEffortLevel.label(level))
            .accessibilityHint(l10n.tr("bar.composer.effort_hint"))
        }
        .inWindowHint(l10n.format("bar.composer.effort_help", ReasoningEffortLevel.label(level), ReasoningEffortLevel.detail(level)))
    }
}

// MARK: - Send

/// Sends the field (as Return does): an accent circle with an arrow, quiet while the field is empty.
struct CommandBarSendButton: View {
    let enabled: Bool
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        CommandBarHoverReader { hovered in
            Button(action: action) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(enabled ? AnyShapeStyle(Color.uiOnAccent) : AnyShapeStyle(.tertiary))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(enabled ? Color.uiAccent : Color.primary.opacity(0.07)))
                    .overlay(Circle().fill(Color.white.opacity(enabled && hovered ? 0.10 : 0)))
                    .contentShape(Circle())
            }
            .buttonStyle(CommandBarPressStyle())
            .disabled(!enabled)
            .animation(.easeOut(duration: 0.12), value: enabled)
        }
        .inWindowHint(l10n.tr("bar.toolbar.send_help"))
        .accessibilityLabel(l10n.tr("bar.composer.send_a11y"))
        .accessibilityHint(l10n.tr("bar.composer.send_hint"))
    }
}
