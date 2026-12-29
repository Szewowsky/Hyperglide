import AppKit
import SwiftUI
import GlideCore

/// The command bar: a 220 pt resting capsule that grows to a 520 pt bar with rows (status, field) and,
/// only when there is something to show, a sheet below (a reply, the conversation, a confirmation, an error).
///
/// Every row shares one grid: a 16 pt glyph column at x 14, then the text column at x 40.
struct CommandPanelView: View {
    static let restingSize = CGSize(width: CommandBarSurface.restingWidth, height: 36)
    static let restingRadius: CGFloat = 18
    static let expandedWidth = CommandBarSurface.expandedWidth
    static let rowHeight: CGFloat = 44
    static let steeringTopRowHeight: CGFloat = 40
    static let expandedRadius: CGFloat = 22

    static let leadingPadding: CGFloat = 14
    static let glyphWidth: CGFloat = 16
    static let glyphGap: CGFloat = 10
    static let textColumnX: CGFloat = leadingPadding + glyphWidth + glyphGap
    static let controlTrailing: CGFloat = 8
    static let sheetTextTrailing: CGFloat = 18
    static let buttonRowTrailing: CGFloat = 12
    static let controlGap: CGFloat = 8
    static let sheetBottom: CGFloat = 14
    static let conversationBottom: CGFloat = 16
    static let sheetSpacing: CGFloat = 12
    /// The column of names in the history: the app's name on one line.
    static let historyNameWidth: CGFloat = 68
    static let replyMaxHeight: CGFloat = 220
    static let confirmMaxHeight: CGFloat = 280
    static let historyMaxHeight: CGFloat = 320
    static let maxHeightFraction: CGFloat = 0.6

    /// True only when a stopped handover card returned unsent text into the field (keeps ordinary "Stopped" unchanged).
    static func usesStoppedRestoredField(surface: CommandBarSurface, outcome: CommandBarOutcome?,
                                         stoppedHeadlineOverride: String?, input: String) -> Bool {
        surface == .finished && outcome == .stopped && stoppedHeadlineOverride != nil && !input.isEmpty
    }

    static func radius(for surface: CommandBarSurface) -> CGFloat {
        surface == .resting ? restingRadius : expandedRadius
    }

    static func minimumHeight(for surface: CommandBarSurface) -> CGFloat {
        surface == .resting ? restingSize.height : rowHeight
    }

    @ObservedObject var model: CommandPanelModel
    let meter: CommandPanelVoiceMeter
    let pointer: CommandBarPointer
    var hintHost: InWindowHintHost? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var controlHeight: CGFloat = 108

    var body: some View {
        let surface = model.surface
        let radius = Self.radius(for: surface)
        let showsModelChecking = model.checkingModelID != nil
            && !model.phase.isBusy
            && model.confirmation == nil
            && model.appleSpeechRequestID == nil
            && model.skillStartCard == nil
            && model.handoverOffer == nil
            && model.clipStatus == nil
            && !(model.isListening && model.isPushToTalkSession)
        let showsSheetBelowChecking = !model.usesHybridCard && model.sheetIsVisible
            && model.surface != .typing
            && (model.surface != .finished || model.latestReply != nil)
        let substitutionLine = (surface != .confirming && surface != .resting && surface != .clip)
            ? model.substitutionText() : nil
        let rows = VStack(spacing: 0) {
            if model.usesHybridCard && model.latestReply != nil {
                HybridCommandBar(model: model, controlHeight: controlHeight)
            } else if model.newThreadNotice && model.surface != .resting {
                CommandBarNewThreadNotice()
                    .transition(.opacity)
            }
            // Both layouts must own the same field. Otherwise the outgoing row can steal keyboard focus.
            CommandBarRows(model: model, meter: meter)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { controlHeight = $0 }
            if showsModelChecking, let checkingID = model.checkingModelID {
                CommandBarModelCheckingRow(modelID: checkingID, onCancel: model.onCancelModelSelection)
                    .padding(.bottom, (showsSheetBelowChecking || substitutionLine != nil) ? CommandPanelView.sheetSpacing : CommandPanelView.sheetBottom)
                    .transition(.identity)
            }
            if let substitutionLine {
                // Always under the control area (status/field/pills), and above History when shown.
                CommandBarSubstitutionRow(text: substitutionLine, hybrid: model.usesHybridCard,
                                          hasSheetBelow: !model.usesHybridCard && model.sheetIsVisible)
                    .transition(.identity)
            }
            if model.usesHybridCard, model.checkingModelID == nil, let hint = model.setupHint,
               !model.phase.isBusy, !model.isListening, model.confirmation == nil,
               model.appleSpeechRequestID == nil, model.skillStartCard == nil,
               model.handoverOffer == nil, model.clipStatus == nil {
                CommandBarHint(text: hint, actionTitle: model.setupHintActionTitle,
                               actionHintKey: model.setupHintActionHintKey, onAction: model.onSetupHintAction)
                    .padding(.bottom, CommandPanelView.sheetBottom)
                    .transition(.identity)
            }
            if model.isShowingSkillSlash {
                CommandBarSkillSlashList(
                    state: model.skillSlash,
                    onSelect: model.onSkillSlashSelect
                )
                .transition(.identity)
            }
            if !model.usesHybridCard && model.sheetIsVisible {
                CommandBarSheet(model: model, meter: meter)
                    .transition(.identity)
            }
            if let task = model.remoteTask, model.surface == .working {
                CommandBarSubstitutionRow(text: task.title, hybrid: false)
                CommandBarSubstitutionRow(text: L10n.tr("task.bar.mouse"), hybrid: false, symbol: "computermouse")
            } else if model.remoteTask != nil, model.surface == .finished, model.latestReply != nil {
                CommandBarSubstitutionRow(text: L10n.tr("task.bar.share"), hybrid: model.usesHybridCard, symbol: "link")
            }
            if model.showsAccess {
                CommandBarAccessRow(minutes: model.remoteAccess?.minutesLeft, action: model.onTurnOffAccess)
                    .transition(.identity)
            }
        }
        let limit = model.showsAccess && model.showsHistory ? model.maxCardHeight + CommandBarAccessRow.height : nil
        CommandBarHeight(limit: limit) { rows }
        .frame(width: model.width)
        .background {
            if model.usesHybridCard {
                let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
                shape.fill(LinearGradient(colors: [Color(white: 0.12), Color(white: 0.057)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(shape.strokeBorder(.white.opacity(0.13), lineWidth: 0.8))
            } else if surface != .listening || !model.isPushToTalkSession {
                let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
                shape.fill(LinearGradient(colors: [Color(white: 0.122), Color(white: 0.078)],
                                          startPoint: .top, endPoint: .bottom))
                    .overlay(shape.strokeBorder(.white.opacity(0.13), lineWidth: 0.75))
            }
        }
        // The window follows this height (a preference key never reached the window here).
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
            model.onContentHeightChange(height)
        }
        .scaleEffect(model.presentScale, anchor: model.displayAnchor.unitPoint)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.9), value: surface)
        // minHeight 0: until the window has grown, overflow goes below instead of the content
        // being centered and cut off at the top.
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: model.displayAnchor.alignment)
        .inWindowHintHost(host: hintHost, pointer: pointer)
        .inWindowHintsDisabled(surface == .confirming || model.isShowingSkillSlash)
        .coordinateSpace(name: CommandBarPointer.space)
        .environmentObject(pointer)
        .followsLook()
        .environment(\.colorScheme, .dark)
        .environment(\.commandBarAnimates, model.isOnScreen)
    }
}

/// Propose the available height to the stack, but let a short conversation use only what it needs.
/// With no limit the stack chooses its natural height, as with vertical fixedSize.
private struct CommandBarHeight: Layout {
    let limit: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(.init(width: proposal.width, height: limit))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: .init(width: bounds.width, height: limit))
    }
}

// MARK: - Rows

/// The top row (resting, listening, transcribing or a status headline) and the field row. They sit in
/// two fixed slots, so the text field keeps its identity (and focus) as the top row comes and goes.
private struct CommandBarRows: View {
    @ObservedObject var model: CommandPanelModel
    let meter: CommandPanelVoiceMeter
    @ObservedObject private var l10n = AppLocalization.shared

    private enum TopRow { case resting, listening, transcribing, clip, status, hybridControls }

    private struct FieldRow {
        var glyph: CommandBarGlyphKind
        var placeholder: String
        var isFirst: Bool
    }

    private var topRow: TopRow? {
        if model.usesHybridCard && (model.surface == .listening || model.surface == .finished) {
            return .hybridControls
        }
        switch model.surface {
        case .resting: return .resting
        case .listening: return .listening
        case .transcribing: return .transcribing
        case .clip: return .clip
        case .working, .steering, .finished: return .status
        case .confirming: return nil
        case .error: return model.panelIsKey ? nil : .status
        case .typing, .conversation: return nil
        }
    }

    private var fieldRow: FieldRow? {
        switch model.surface {
        case .typing, .conversation:
            let prompt = l10n.tr(model.usesHybridCard ? "bar.prompt.talk_or_type" : "bar.prompt.what_to_do")
            return FieldRow(glyph: .ember, placeholder: model.surface == .conversation ? l10n.tr("bar.prompt.followup") : prompt, isFirst: true)
        case .error where model.panelIsKey:
            return FieldRow(glyph: .error, placeholder: l10n.tr("bar.prompt.what_to_do"), isFirst: true)
        case .finished where CommandPanelView.usesStoppedRestoredField(
            surface: model.surface,
            outcome: model.outcome,
            stoppedHeadlineOverride: model.stoppedHeadlineOverride,
            input: model.input
        ):
            return FieldRow(glyph: .ember, placeholder: l10n.tr("bar.prompt.what_to_do"), isFirst: false)
        case .steering:
            return FieldRow(glyph: .none, placeholder: l10n.tr("bar.prompt.steer"), isFirst: false)
        default:
            return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let topRow {
                switch topRow {
                case .resting: CommandBarRestingRow(model: model)
                case .listening: CommandBarListeningRow(model: model, meter: meter)
                case .transcribing: CommandBarTranscribingRow(model: model)
                case .clip: CommandBarClipRow(model: model)
                case .status: CommandBarStatusRow(model: model)
                case .hybridControls:
                    CommandBarComposerToolbar(model: model, voiceMeter: model.isListening ? meter : nil)
                }
            }
            if let fieldRow {
                let toolbar = fieldRow.isFirst && model.showsComposerToolbar
                CommandBarFieldRow(model: model, meter: meter, glyph: fieldRow.glyph, placeholder: fieldRow.placeholder,
                                   isFirst: fieldRow.isFirst, showsMic: !toolbar)
                if toolbar {
                    // Its own slot under the field: picking a model or a level never rebuilds the field.
                    CommandBarComposerToolbar(model: model)
                        .transition(.opacity)
                }
            }
        }
    }
}

/// One row on the shared grid: glyph column (which turns into the minimize X on hover), text column,
/// trailing controls. Empty areas drag the bar; a click without a drag focuses the field.
private struct CommandBarRow<TextColumn: View, Trailing: View>: View {
    @ObservedObject var model: CommandPanelModel
    var height: CGFloat = CommandPanelView.rowHeight
    var glyph: CommandBarGlyphKind
    /// The first row hosts the minimize X while hovered (never on the confirmation).
    var allowsMinimize: Bool
    var leadingPadding: CGFloat = CommandPanelView.leadingPadding
    var glyphGap: CGFloat = CommandPanelView.glyphGap
    var trailingPadding: CGFloat = CommandPanelView.controlTrailing
    @ViewBuilder var text: () -> TextColumn
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        let showsX = allowsMinimize && model.isHovered && model.surface != .confirming
        HStack(spacing: 0) {
            ZStack {
                CommandBarGlyph(kind: glyph)
                    .opacity(showsX ? 0 : 1)
                    .allowsHitTesting(false)
                if showsX {
                    CommandBarMinimizeButton(hotKeyName: model.hotKeyName) { model.onMinimize() }
                        .transition(.opacity)
                }
            }
            .frame(width: CommandPanelView.glyphWidth, height: height)
            .animation(.easeOut(duration: 0.12), value: showsX)
            .padding(.leading, leadingPadding)
            .padding(.trailing, glyphGap)
            text()
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
                .padding(.leading, CommandPanelView.controlGap)
        }
        .padding(.trailing, trailingPadding)
        .frame(height: height)
        .background(CommandPanelDragArea(onClick: { model.onRowClicked() }, onDragStarted: { model.onDragStarted() },
                                         onDragEnded: { model.onDragEnded() }))
    }
}

private struct CommandBarRestingRow: View {
    @ObservedObject var model: CommandPanelModel
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        CommandBarRow(model: model, height: CommandPanelView.restingSize.height,
                      glyph: model.newThreadNotice ? .check : (model.setupHint != nil && model.checkingModelID == nil ? .ring : .ember),
                      allowsMinimize: true, trailingPadding: 6) {
            Text(model.newThreadNotice ? l10n.tr("bar.resting.new_thread") : (model.hybridBar ? l10n.tr("bar.resting.talk_or_type") : Brand.name))
                .font(.system(size: (model.hybridBar || model.newThreadNotice) ? 13 : 11,
                              weight: (model.hybridBar || model.newThreadNotice) ? .medium : .semibold))
                .tracking((model.hybridBar || model.newThreadNotice) ? 0 : 1.05)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .allowsHitTesting(false)
        } trailing: {
            HStack(spacing: 5) {
                CommandBarSettingsButton(action: model.onSettings)
                if model.hybridBar {
                    CommandBarDisc(symbol: "mic", size: 25, title: l10n.tr("bar.resting.talk_title"),
                                   hint: l10n.format("bar.resting.talk_hint", model.pauseText), action: model.onToggleVoice)
                } else {
                    CommandBarMicButton(isListening: false, diameter: 24, meter: nil,
                                        hotKeyName: model.pushToTalk ? model.hotKeyName : "") { model.onToggleVoice() }
                }
            }
        }
        // The 220x36 resting capsule has no room for tooltips without covering its label or buttons.
        .inWindowHintsDisabled()
    }
}

private struct CommandBarListeningRow: View {
    @ObservedObject var model: CommandPanelModel
    let meter: CommandPanelVoiceMeter
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        if model.isPushToTalkSession {
            VoicePill(meter: meter, finish: model.onToggleVoice)
        } else {
            HStack(spacing: 7) {
                Image(systemName: "waveform").foregroundStyle(Color.uiAccent)
                Text(l10n.tr("bar.listening.title")).fontWeight(.semibold)
                Spacer()
                Text(l10n.format("bar.listening.pause_sending", model.pauseText)).foregroundStyle(.secondary)
                Button("Esc", action: model.onEscape)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                    .inWindowHint(l10n.tr("bar.listening.esc_help"))
                    .accessibilityLabel(l10n.tr("bar.listening.esc_a11y"))
            }
            .font(.system(size: 12))
            .padding(.horizontal, 17)
            .frame(height: 36)
            GlyphDictationView(transcript: model.liveTranscript ?? "", meter: meter, finish: model.onToggleVoice)
        }
    }
}

/// Live words in the text column, newest visible; "Listening…" before any arrive.
private struct CommandBarTranscript: View {
    let text: String?
    let instruction: String

    var body: some View {
        if let text, !text.isEmpty {
            Text(text)
                .font(.system(size: 15))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.head)
        } else {
            Text(instruction)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

private struct CommandBarTranscribingRow: View {
    @ObservedObject var model: CommandPanelModel
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let preview = model.settlingTranscript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        CommandBarRow(model: model, glyph: .ember, allowsMinimize: true) {
            HStack(alignment: .lastTextBaseline, spacing: 2) {
                if preview.isEmpty {
                    Text(l10n.tr("bar.transcribing"))
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(preview)
                        .font(.system(size: 15))
                        .foregroundStyle(.primary)
                        .opacity(0.6)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                CommandBarEllipsis()
            }
            .allowsHitTesting(false)
        } trailing: {
            CommandBarTranscribingDots()
        }
    }
}

/// Working, the steering top row, confirming, error (not key) and finished: glyph, headline, and while
/// busy the elapsed time and Stop.
private struct CommandBarStatusRow: View {
    @ObservedObject var model: CommandPanelModel
    @ObservedObject private var l10n = AppLocalization.shared

    private var glyph: CommandBarGlyphKind {
        switch model.surface {
        case .confirming: return .hand
        case .error:
            if case .unknownCritical = model.errorKind { return .notice }
            return .error
        case .finished:
            switch model.remoteTask?.state {
            case .yourTurn: return .hand
            case .error: return .error
            case .interrupted: return .stopped
            default: return model.outcome == .stopped ? .stopped : .check
            }
        default:
            switch model.phase {
            case .acting: return .arc
            case .paused: return .pause
            default: return .emberBreathing
            }
        }
    }

    var body: some View {
        let isSteeringTop = model.surface == .steering
        let headline = model.headline
        CommandBarRow(model: model,
                      height: isSteeringTop ? CommandPanelView.steeringTopRowHeight : CommandPanelView.rowHeight,
                      glyph: glyph, allowsMinimize: true) {
            CommandBarHeadline(text: model.compactTask ? model.taskLabel : headline.text,
                               emphasized: model.compactTask || headline.emphasized, quietStyle: isSteeringTop || model.compactTask)
                .allowsHitTesting(false)
        } trailing: {
            if model.compactTask {
                HStack(spacing: 9) {
                    if !model.escapeArmed {
                        CommandBarElapsed(startedAt: model.taskStartedAt, escapeArmed: false, tooltip: model.latencyText)
                    }
                    CommandBarDisc(symbol: "stop.fill", size: 28, title: l10n.tr("bar.status.stop_task"), hint: l10n.tr("bar.status.stop_task_hint"),
                                   action: model.onStop)
                }
            } else if model.phase.isBusy {
                HStack(spacing: CommandPanelView.controlGap) {
                    CommandBarElapsed(startedAt: model.taskStartedAt, escapeArmed: model.escapeArmed,
                                      tooltip: model.latencyText)
                    CommandBarStopButton { model.onStop() }
                }
            } else if model.surface == .finished && !CommandPanelView.usesStoppedRestoredField(
                surface: model.surface,
                outcome: model.outcome,
                stoppedHeadlineOverride: model.stoppedHeadlineOverride,
                input: model.input
            ) {
                HStack(spacing: 6) {
                    if let reply = model.latestReply {
                        CommandBarCopyReply(text: reply.text)
                    }
                    CommandBarSettingsButton(action: model.onSettings)
                    CommandBarMicButton(isListening: false, diameter: 26, meter: nil, action: model.onToggleVoice)
                }
            }
        }
        // Never expose the user's command text in a tooltip.
        .inWindowHint(model.surface == .working || model.surface == .steering ? "" : (model.latencyText ?? ""))
    }
}

private struct CommandBarHeadline: View {
    let text: String
    let emphasized: Bool
    /// The steering top row: always 13 pt secondary.
    let quietStyle: Bool

    var body: some View {
        Text(text)
            .font(.system(size: quietStyle ? 13 : 13.5, weight: emphasized && !quietStyle ? .medium : .regular))
            .foregroundStyle(emphasized && !quietStyle ? HierarchicalShapeStyle.primary : .secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .contentTransition(.opacity)
            .animation(.easeOut(duration: 0.18), value: text)
    }
}

private struct CommandBarFieldRow: View {
    @ObservedObject var model: CommandPanelModel
    let meter: CommandPanelVoiceMeter
    let glyph: CommandBarGlyphKind
    let placeholder: String
    let isFirst: Bool
    /// The microphone sits at the end of the field unless the composer's toolbar holds it.
    var showsMic = true
    var leadingPadding: CGFloat = CommandPanelView.leadingPadding
    var glyphGap: CGFloat = CommandPanelView.glyphGap
    var trailingPadding: CGFloat = CommandPanelView.controlTrailing
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        CommandBarRow(
            model: model,
            glyph: glyph,
            allowsMinimize: isFirst,
            leadingPadding: leadingPadding,
            glyphGap: glyphGap,
            trailingPadding: trailingPadding
        ) {
            if model.isListening {
                CommandBarTranscript(text: model.liveTranscript, instruction: l10n.tr(model.isPushToTalkSession
                    ? "bar.field.ptt_steer" : "bar.field.talk_continue"))
                    .allowsHitTesting(false)
            } else {
                CommandPanelTextField(
                    text: $model.input,
                    placeholder: placeholder,
                    fontSize: 15,
                    onReturn: { model.onReturn() },
                    onEscape: { model.onEscape() },
                    onMoveUp: { model.onSkillSlashMove(-1) },
                    onMoveDown: { model.onSkillSlashMove(1) },
                    onTab: { model.onSkillSlashTab() },
                    onEdit: { model.onTextEdited() },
                    onCreate: {
                        model.textField = $0
                        model.onFieldCreated()
                    }
                )
            }
        } trailing: {
            if showsMic {
                CommandBarMicButton(isListening: model.isListening, diameter: 28,
                                    meter: model.isListening ? meter : nil,
                                    hotKeyName: model.pushToTalk ? model.hotKeyName : "") { model.onToggleVoice() }
            }
        }
    }
}

// MARK: - Glyphs

private enum CommandBarGlyphKind: Equatable {
    case none, ember, emberBreathing, ring, arc, hand, notice, check, stopped, error, pause, info
    /// Recording the screen and the Mac's sound (an Astra clip): red, unlike the microphone's ember.
    case record
}

/// The glyph column: Glide's ember (still or breathing), the acting arc, and state symbols.
private struct CommandBarGlyph: View {
    let kind: CommandBarGlyphKind
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.commandBarAnimates) private var animates

    var body: some View {
        Group {
            switch kind {
            case .none:
                Color.clear.frame(width: 1, height: 1)
            case .ember:
                Circle().fill(Color.uiAccent).frame(width: 7, height: 7)
            case .emberBreathing:
                if reduceMotion || !animates {
                    Circle().fill(Color.uiAccent).frame(width: 7, height: 7)
                } else {
                    Circle().fill(Color.uiAccent).frame(width: 7, height: 7)
                        .phaseAnimator([1.0, 0.35]) { dot, opacity in
                            dot.opacity(opacity)
                        } animation: { _ in .easeInOut(duration: 1.4) }
                }
            case .ring:
                Circle().strokeBorder(Color.uiAccent, lineWidth: 1.5).frame(width: 7, height: 7)
            case .arc:
                CommandBarArc()
            case .hand:
                Image(systemName: "hand.raised.fill").font(.system(size: 12)).foregroundStyle(Color.uiNotice)
            case .notice:
                Image(systemName: "questionmark.circle.fill").font(.system(size: 14)).foregroundStyle(Color.uiNotice)
            case .check:
                Image(systemName: "checkmark.circle.fill").font(.system(size: 14)).foregroundStyle(Color.uiAccent)
            case .stopped:
                ZStack {
                    Circle().fill(Color.primary.opacity(0.08))
                    Image(systemName: "stop.fill").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                .frame(width: 16, height: 16)
            case .error:
                Image(systemName: "exclamationmark.circle.fill").font(.system(size: 14))
                    .foregroundStyle(Color(nsColor: .systemRed))
            case .pause:
                Image(systemName: "pause.fill").font(.system(size: 10)).foregroundStyle(.secondary)
            case .info:
                Image(systemName: "info.circle").font(.system(size: 12)).foregroundStyle(.tertiary)
            case .record:
                Image(systemName: "record.circle.fill").font(.system(size: 13))
                    .foregroundStyle(Color(nsColor: .systemRed))
            }
        }
        .accessibilityElement()
        .accessibilityLabel(Self.label(for: kind))
        .accessibilityHidden(kind == .none)
    }

    private static func label(for kind: CommandBarGlyphKind) -> String {
        switch kind {
        case .none, .ember, .ring: return L10n.tr("bar.glyph.ready")
        case .emberBreathing: return L10n.tr("bar.glyph.thinking")
        case .arc: return L10n.tr("bar.glyph.working")
        case .hand, .notice: return L10n.tr("bar.glyph.confirm")
        case .check: return L10n.tr("bar.glyph.done")
        case .stopped: return L10n.tr("bar.glyph.stopped")
        case .error: return L10n.tr("bar.glyph.error")
        case .pause: return L10n.tr("bar.glyph.paused")
        case .info: return L10n.tr("bar.glyph.hint")
        case .record: return L10n.tr("bar.glyph.recording")
        }
    }
}

/// Three quarters of a ring, turning once every 0.9 s; a still, faint full ring under Reduce Motion.
private struct CommandBarArc: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.commandBarAnimates) private var animates

    var body: some View {
        if reduceMotion {
            Circle()
                .stroke(Color.uiAccent.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .frame(width: 12, height: 12)
        } else {
            TimelineView(.animation(minimumInterval: nil, paused: !animates)) { context in
                let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9
                Circle()
                    .trim(from: 0, to: 0.75)
                    .stroke(Color.uiAccent, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .frame(width: 12, height: 12)
                    .rotationEffect(.degrees(turn * 360))
            }
        }
    }
}

/// Three dots that pulse in turn after committed words; a still "…" under Reduce Motion. They sit on the
/// text baseline like a real ellipsis and share the words' dimmed tone (never brighter than the text).
private struct CommandBarEllipsis: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.commandBarAnimates) private var animates
    /// The committed words are primary at 60%; the dots peak at the same tone.
    private static let tone: Double = 0.6

    var body: some View {
        if reduceMotion {
            Text("…").font(.system(size: 15)).foregroundStyle(.primary).opacity(Self.tone)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animates)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: 2.5) {
                    ForEach(0..<3, id: \.self) { index in
                        let phase = ((t - Double(index) * 0.15) / 0.9).truncatingRemainder(dividingBy: 1)
                        let wave = 0.5 - 0.5 * cos(2 * .pi * (phase < 0 ? phase + 1 : phase))
                        Circle()
                            .fill(Color.primary)
                            .frame(width: 3, height: 3)
                            .opacity(Self.tone * (0.3 + 0.7 * wave))
                    }
                }
                // Bottom of the dots on the words' baseline (a shape's baseline is its bottom edge).
                .alignmentGuide(.lastTextBaseline) { $0[.bottom] }
                .accessibilityHidden(true)
            }
        }
    }
}

/// Where the waveform was, while committed words wait for the task to start.
/// An Astra clip: a short title and how it ends, both cut at the end if ever too long (never the start).
/// Recording shows a red dot and the seconds so far; the microphone is not involved.
private struct CommandBarClipRow: View {
    @ObservedObject var model: CommandPanelModel
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let status = model.clipStatus
        CommandBarRow(model: model, glyph: status?.stage == .recording ? .record : .emberBreathing, allowsMinimize: false) {
            VStack(alignment: .leading, spacing: 1) {
                Text(status?.title ?? "Astra")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                Text(status?.detail ?? "")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.tail)
            .minimumScaleFactor(0.85)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
        } trailing: {
            HStack(spacing: CommandPanelView.controlGap) {
                if status?.stage == .recording {
                    CommandBarElapsed(startedAt: status?.startedAt, escapeArmed: false, tooltip: l10n.tr("bar.clip.max_duration"))
                } else if status?.stage == .analyzing {
                    CommandBarTranscribingDots()
                        .frame(width: 28)
                }
                Button { model.onCancelClip() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .inWindowHint(l10n.tr("bar.clip.cancel_help"))
                .accessibilityLabel(l10n.tr("bar.clip.cancel_a11y"))
            }
        }
    }
}

private struct CommandBarTranscribingDots: View {
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { _ in
                Circle().fill(Color.uiAccent.opacity(0.4)).frame(width: 4, height: 4)
            }
        }
        .frame(width: 88, height: 28)
        .accessibilityLabel(l10n.tr("bar.transcribing.sending_a11y"))
    }
}

// MARK: - Controls

/// Reports whether the pointer (from the hosting view's tracking) is over this view.
struct CommandBarHoverReader<Content: View>: View {
    @EnvironmentObject private var pointer: CommandBarPointer
    @State private var frame: CGRect = .zero
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(pointer.location.map { frame.contains($0) } ?? false)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(CommandBarPointer.space)) }) { frame = $0 }
    }
}

struct CommandBarIconButtonStyle: ButtonStyle {
    let diameter: CGFloat
    let hovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(hovered ? HierarchicalShapeStyle.primary : .secondary)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(Color.primary.opacity(configuration.isPressed ? 0.14 : hovered ? 0.08 : 0)))
            .contentShape(Circle())
    }
}

struct CommandBarMicButton: View {
    let isListening: Bool
    let diameter: CGFloat
    let meter: CommandPanelVoiceMeter?
    var hotKeyName: String = ""
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        if isListening, let meter {
            CommandBarWaveformButton(meter: meter, action: action)
        } else {
            CommandBarHoverReader { hovered in
                Button(action: action) {
                    Image(systemName: "mic")
                        .font(.system(size: diameter < 28 ? 12 : 13, weight: .medium))
                }
                .buttonStyle(CommandBarIconButtonStyle(diameter: diameter, hovered: hovered))
            }
            .inWindowHint(l10n.tr("bar.mic.help_base")
                  + (hotKeyName.isEmpty ? "" : l10n.format("bar.mic.help_ptt", hotKeyName)))
            .accessibilityLabel(l10n.tr("bar.mic.a11y"))
            .accessibilityHint(l10n.tr("bar.mic.help_base")
                  + (hotKeyName.isEmpty ? "" : l10n.format("bar.mic.help_ptt", hotKeyName)))
        }
    }
}

/// 13 accent bars mirrored around the center, driven by the meter's recent levels. It is data, so it
/// stays under Reduce Motion (and does nothing while the room is quiet).
private struct CommandBarWaveformButton: View {
    @ObservedObject var meter: CommandPanelVoiceMeter
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let heights = CommandBarWaveform.heights(history: meter.history)
        Button(action: action) {
            HStack(spacing: 2.5) {
                ForEach(heights.indices, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 1.25, style: .continuous)
                        .fill(Color.uiAccent)
                        .frame(width: 2.5, height: heights[index])
                }
            }
            .animation(.easeOut(duration: 0.08), value: heights)
            .frame(width: 88, height: 28)
            .background(Capsule().fill(Color.uiAccent.opacity(0.14)))
            .contentShape(Capsule())
        }
        .buttonStyle(CommandBarPressStyle())
        .inWindowHint(l10n.tr("bar.waveform.stop_help"))
        .accessibilityLabel(l10n.tr("bar.waveform.stop_a11y"))
    }
}

struct CommandBarPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Stop: a labelled red capsule, shown whenever a task runs.
private struct CommandBarStopButton: View {
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        CommandBarHoverReader { hovered in
            Button(action: action) {
                HStack(spacing: 5) {
                    Image(systemName: "stop.fill").font(.system(size: 8, weight: .bold))
                    Text(l10n.tr("bar.stop.button")).font(.system(size: 12.5, weight: .semibold))
                }
            }
            .buttonStyle(CommandBarStopStyle(hovered: hovered))
        }
        .inWindowHint(l10n.tr("bar.stop.help"))
        .accessibilityLabel(l10n.tr("bar.stop.a11y"))
        .accessibilityHint(l10n.tr("bar.stop.help"))
    }
}

private struct CommandBarStopStyle: ButtonStyle {
    let hovered: Bool
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        let base: Double = colorScheme == .dark ? 0.18 : 0.12
        let fill = base + (configuration.isPressed ? 0.14 : hovered ? 0.08 : 0)
        configuration.label
            .foregroundStyle(Color(nsColor: .systemRed))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Capsule().fill(Color(nsColor: .systemRed).opacity(fill)))
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

/// The minimize X that replaces the glyph while the pointer rests on the bar. It only hides the bar.
struct CommandBarMinimizeButton: View {
    let hotKeyName: String
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        CommandBarHoverReader { hovered in
            Button(action: action) {
                Image(systemName: "xmark")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(hovered ? HierarchicalShapeStyle.primary : .secondary)
                    .frame(width: 16, height: 16)
                    .background(Circle().fill(Color.primary.opacity(hovered ? 0.16 : 0.10)))
                    .contentShape(Circle())
            }
            .buttonStyle(CommandBarPressStyle())
        }
        .inWindowHint(hotKeyName.isEmpty ? l10n.tr("bar.minimize.help") : l10n.format("bar.minimize.help_key", hotKeyName))
        .accessibilityLabel(l10n.tr("bar.minimize.a11y"))
    }
}

/// Elapsed task time (m:ss); for a second after the first Esc, how to stop instead.
private struct CommandBarElapsed: View {
    let startedAt: Date?
    let escapeArmed: Bool
    let tooltip: String?
    @Environment(\.commandBarAnimates) private var animates
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Group {
            if escapeArmed {
                Text(l10n.tr("bar.elapsed.escape_armed"))
                    .foregroundStyle(.secondary)
            } else if let startedAt, !animates {
                Text(CommandBarTiming.elapsedText(Date().timeIntervalSince(startedAt)))
                    .foregroundStyle(SettingsTheme.inkSecondary)
            } else if let startedAt {
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    Text(CommandBarTiming.elapsedText(context.date.timeIntervalSince(startedAt)))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                }
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .lineLimit(1)
        .fixedSize()
        .inWindowHint(tooltip ?? "")
    }
}

/// Text buttons in sheets: 28 pt, secondary (neutral fill) or prominent (accent fill).
private struct CommandBarButtonStyle: ButtonStyle {
    let prominent: Bool
    var hovered = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.look) private var look
    @Environment(\.colorScheme) private var colorScheme

    private var hoverOverlay: Color {
        let colors = look.colors
        let accent = colors.accent(dark: colorScheme == .dark)
        // Darken under white ink and lighten under dark ink so hover never drops contrast below 4.5.
        return colors.ink(on: accent).luminance > 0.5 ? .black : .white
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: prominent ? .semibold : .medium))
            .padding(.horizontal, 12)
            .frame(height: 28)
            .foregroundStyle(!isEnabled ? Color.secondary : (prominent ? Color.uiOnAccent : Color.primary))
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(!isEnabled ? Color.primary.opacity(0.05) : (prominent ? Color.uiAccent : Color.primary.opacity(hovered ? 0.13 : 0.07)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hoverOverlay.opacity(isEnabled && prominent && hovered ? 0.08 : 0))
            )
            .opacity(!isEnabled ? 0.65 : (configuration.isPressed ? 0.75 : 1))
            .contentShape(Rectangle())
    }
}

private struct CommandBarTextButton: View {
    let title: String
    let prominent: Bool
    var role: ButtonRole? = nil
    var key: String?
    /// When false and `key != nil`, the button keeps the keyed width (with title centered) so gaining
    /// keyboard focus never shifts button x-coordinates.
    var showsKey: Bool = true
    let action: () -> Void

    var body: some View {
        CommandBarHoverReader { hovered in
            Button(role: role, action: action) {
                ZStack {
                    if let key {
                        HStack(spacing: 6) {
                            Text(title)
                            Text(key).font(.system(size: 11, weight: .medium))
                        }
                        .opacity(0)
                        .accessibilityHidden(true)
                    }
                    HStack(spacing: 6) {
                        Text(title)
                        if let key, showsKey {
                            Text(key)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(prominent ? Color.uiOnAccent : SettingsTheme.inkSecondary)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .buttonStyle(CommandBarButtonStyle(prominent: prominent, hovered: hovered))
        }
    }
}

// MARK: - Sheet

/// What shows below the rows: the setup hint, the latest reply, the conversation, the confirmation or the error.
private struct CommandBarSheet: View {
    @ObservedObject var model: CommandPanelModel
    let meter: CommandPanelVoiceMeter

    var body: some View {
        Group {
            if model.showsHistory {
                VStack(alignment: .leading, spacing: CommandPanelView.sheetSpacing) {
                    CommandBarHistory(model: model)
                    if let notice = model.permissionNotice {
                        CommandBarPermissionNoticeRow(
                            notice: notice,
                            onPrimary: { model.onPermissionPrimaryAction(notice) },
                            onSecondary: notice.secondaryAction != nil ? { model.onPermissionSecondaryAction(notice) } : nil,
                            onNotNow: { model.onPermissionNotNow(notice.requirement) }
                        )
                        .transition(.identity)
                    } else if model.checkingModelID == nil, let hint = model.setupHint {
                        CommandBarHint(text: hint, actionTitle: model.setupHintActionTitle,
                                       actionHintKey: model.setupHintActionHintKey, onAction: model.onSetupHintAction)
                            .transition(.identity)
                    }
                }
                .padding(.bottom, CommandPanelView.conversationBottom)
            } else {
                switch model.surface {
                case .typing:
                    if let notice = model.permissionNotice {
                        CommandBarPermissionNoticeRow(
                            notice: notice,
                            onPrimary: { model.onPermissionPrimaryAction(notice) },
                            onSecondary: notice.secondaryAction != nil ? { model.onPermissionSecondaryAction(notice) } : nil,
                            onNotNow: { model.onPermissionNotNow(notice.requirement) }
                        )
                        .padding(.bottom, CommandPanelView.sheetBottom)
                        .transition(.identity)
                    } else if model.checkingModelID == nil, let hint = model.setupHint {
                        CommandBarHint(text: hint, actionTitle: model.setupHintActionTitle,
                                       actionHintKey: model.setupHintActionHintKey, onAction: model.onSetupHintAction)
                            .padding(.bottom, CommandPanelView.sheetBottom)
                            .transition(.identity)
                    }
                case .confirming:
                    if let offer = model.handoverOffer, let requestID = model.handoverRequestID {
                        CommandBarHandoverCard(
                            requestID: requestID,
                            offer: offer,
                            shownAt: model.handoverShownAtDate,
                            notice: model.handoverNotice,
                            countdownBucket: model.handoverCountdownBucket,
                            showsEscapeKey: model.panelIsKey,
                            focus: model.handoverFocus,
                            privateInCapture: model.handoverPrivateInCapture,
                            maxCardHeight: model.maxCardHeight,
                            onMinimize: model.onMinimize,
                            onAnswer: model.onHandoverAnswer
                        )
                        .id(requestID)
                        .transition(.identity)
                    } else if let requestID = model.appleSpeechRequestID {
                        CommandBarAppleSpeechConsentCard(
                            requestID: requestID,
                            attemptRefused: model.appleSpeechAttemptRefused,
                            voiceRefusal: model.appleSpeechVoiceRefusal,
                            showsStop: model.phase.isBusy,
                            onStop: model.onStop,
                            onMinimize: model.onMinimize,
                            onAnswer: model.onAppleSpeechAnswer
                        )
                        .id(requestID)
                        .transition(.identity)
                    } else if let standbyCard = model.standbyConsentCard {
                        CommandBarStandbyConsentCard(
                            card: standbyCard,
                            showsEscapeKey: model.panelIsKey,
                            showsStop: model.phase.isBusy,
                            onStop: model.onStop,
                            onMinimize: model.onMinimize,
                            onAnswer: model.onStandbyConsentAnswer
                        )
                        .id(standbyCard.id)
                        .transition(.identity)
                    } else if let skillCard = model.skillStartCard {
                        CommandBarSkillStartCard(
                            card: skillCard,
                            showsEscapeKey: model.panelIsKey,
                            showsStop: model.phase.isBusy,
                            focus: model.skillStartFocus,
                            onStop: model.onStop,
                            onMinimize: model.onMinimize,
                            onAnswer: model.onSkillStartAnswer
                        )
                        .id(skillCard.id)
                        .transition(.identity)
                    } else if let question = model.confirmation {
                        let confirmationID = model.confirmationID ?? UUID()
                        VStack(spacing: 0) {
                            CommandBarConfirm(
                                confirmationID: confirmationID,
                                question: question,
                                prompt: model.confirmationPrompt,
                                source: model.confirmationSource,
                                panelIsKey: model.panelIsKey,
                                inputIsEmpty: model.input.isEmpty,
                                showsEscapeKey: model.panelIsKey,
                                showsReturnKey: model.panelIsKey && model.input.isEmpty && model.confirmationAnswer.allowsReturn
                                    && model.confirmationFocus != .cancel,
                                showsStop: model.phase.isBusy,
                                answer: model.confirmationAnswer,
                                focus: model.confirmationFocus,
                                attemptRefused: model.confirmationAttemptRefused,
                                voiceRefusal: model.confirmationVoiceRefusal,
                                privateInCapture: model.confirmationPrivateInCapture,
                                maxCardHeight: model.maxCardHeight,
                                onStop: model.onStop,
                                onMinimize: model.onMinimize,
                                onAnswer: { id, approved in
                                    if model.confirmationID != nil {
                                        model.onConfirmAnswer(id, approved)
                                    } else {
                                        model.onConfirm(approved)
                                    }
                                }
                            )
                            .id(confirmationID)
                            Rectangle()
                                .fill(SettingsTheme.hairline)
                                .frame(height: 1)
                                .padding(.horizontal, ConsentCardMetrics.inset)
                                .accessibilityHidden(true)
                            // Always present so clicking the card (making it key) never changes card height.
                            // Typed words answer the card as a steer (it declines, then sends them).
                            CommandBarFieldRow(
                                model: model,
                                meter: meter,
                                glyph: .none,
                                placeholder: L10n.tr("bar.prompt.confirm_steer"),
                                isFirst: false,
                                leadingPadding: ConsentCardMetrics.inset,
                                glyphGap: CommandPanelView.glyphGap,
                                trailingPadding: ConsentCardMetrics.inset
                            )
                        }
                        .transition(.identity)
                    }
                case .error:
                    if let message = model.newestError {
                        CommandBarErrorBody(model: model, message: message)
                    }
                case .listening, .transcribing:
                    if let message = model.voiceReply {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text(message.role == .error ? L10n.tr("bar.message.error") : model.outcome == .described ? L10n.tr("bar.message.astra_clip") : "Hyperglide")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(message.role == .error ? Color.red : Color.uiAccent)
                                Spacer()
                                CommandBarCopyReply(text: message.text)
                            }
                            .padding(.horizontal, 18)
                            .frame(height: 34)
                            CommandBarReply(message: message, isClip: model.outcome == .described,
                                            isStreaming: model.isWritingReply && message.id == model.latestReply?.id)
                                .padding(.bottom, CommandPanelView.sheetBottom)
                        }
                        .background(Color(white: 0.095), in: RoundedRectangle(cornerRadius: 17))
                        .padding(.top, model.isPushToTalkSession ? 6 : 0)
                    }
                default:
                    if model.latestReply != nil
                        || (model.surface == .finished && (model.permissionNotice != nil || (model.setupHint != nil && model.checkingModelID == nil))) {
                        VStack(alignment: .leading, spacing: CommandPanelView.sheetSpacing) {
                            if let reply = model.latestReply {
                                CommandBarReply(message: reply, isClip: model.outcome == .described,
                                                isStreaming: model.isWritingReply)
                            }
                            if model.surface == .finished, let notice = model.permissionNotice {
                                CommandBarPermissionNoticeRow(
                                    notice: notice,
                                    onPrimary: { model.onPermissionPrimaryAction(notice) },
                                    onSecondary: notice.secondaryAction != nil ? { model.onPermissionSecondaryAction(notice) } : nil,
                                    onNotNow: { model.onPermissionNotNow(notice.requirement) }
                                )
                                .transition(.identity)
                            } else if model.surface == .finished, model.checkingModelID == nil, let hint = model.setupHint {
                                CommandBarHint(text: hint, actionTitle: model.setupHintActionTitle,
                                               actionHintKey: model.setupHintActionHintKey, onAction: model.onSetupHintAction)
                                    .transition(.identity)
                            }
                        }
                        .padding(.bottom, CommandPanelView.sheetBottom)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CommandPanelDragArea(onClick: { model.onRowClicked() }, onDragStarted: { model.onDragStarted() },
                                         onDragEnded: { model.onDragEnded() }))
    }
}

private struct CommandBarModelCheckingRow: View {
    let modelID: String
    let onCancel: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        HStack(spacing: CommandPanelView.controlGap) {
            ProgressView()
                .controlSize(.small)
                .frame(width: CommandPanelView.glyphWidth)
                .padding(.leading, CommandPanelView.leadingPadding)
                .accessibilityHidden(true)
            Text(l10n.tr("settings.claude.checking"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            CommandBarTextButton(title: l10n.tr("provider.key.cancel"), prominent: false, action: onCancel)
                .fixedSize()
                .accessibilityLabel(l10n.tr("provider.key.cancel"))
                .accessibilityHint(l10n.format("bar.model.cancel_a11y_hint", ModelChoice.displayName(for: modelID)))
        }
        .padding(.trailing, CommandPanelView.buttonRowTrailing)
        .padding(.top, 4)
    }
}

/// Missing macOS permission notice in the bar: one calm sentence with "Not now" and action buttons
/// ("Turn on", "Open System Settings", or "Turn on" + "Reopen") when reminders are active, or a brief
/// quiet reason alone when snoozed until the end of the day.
/// Never uses `.help()` or `toolTip` (hidden surface).
private struct CommandBarPermissionNoticeRow: View {
    let notice: CommandBarPermissionNotice
    let onPrimary: () -> Void
    let onSecondary: (() -> Void)?
    let onNotNow: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                CommandBarGlyph(kind: .info)
                    .frame(width: CommandPanelView.glyphWidth)
                    .padding(.leading, CommandPanelView.leadingPadding)
                    .padding(.trailing, CommandPanelView.glyphGap)
                Text(notice.message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary.opacity(0.92))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.trailing, CommandPanelView.sheetTextTrailing)

            if notice.showsActions {
                HStack(spacing: CommandPanelView.controlGap) {
                    Spacer(minLength: 0)
                    CommandBarTextButton(title: l10n.tr("permission.missing.action.not_now"), prominent: false, action: onNotNow)
                        .fixedSize(horizontal: true, vertical: false)
                    if let secondaryKey = notice.secondaryButtonTitleKey, let onSecondary {
                        CommandBarTextButton(title: l10n.tr(secondaryKey), prominent: false, action: onSecondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    CommandBarTextButton(title: l10n.tr(notice.primaryButtonTitleKey), prominent: true, action: onPrimary)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.leading, CommandPanelView.textColumnX)
                .padding(.trailing, CommandPanelView.buttonRowTrailing)
            }
        }
    }
}

private struct CommandBarHint: View {
    let text: String
    var actionTitle: String? = nil
    var actionHintKey: String? = nil
    var onAction: (() -> Void)? = nil
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                CommandBarGlyph(kind: .info)
                    .frame(width: CommandPanelView.glyphWidth)
                    .padding(.leading, CommandPanelView.leadingPadding)
                    .padding(.trailing, CommandPanelView.glyphGap)
                Text(CommandPanelCommandText.attributed(text, baseSize: 12.5, cached: true))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.trailing, CommandPanelView.sheetTextTrailing)

            if let actionTitle, let onAction {
                HStack(spacing: CommandPanelView.controlGap) {
                    Spacer(minLength: 0)
                    CommandBarTextButton(title: actionTitle, prominent: true, action: onAction)
                        .accessibilityLabel(actionTitle)
                        .accessibilityHint(actionHintKey.map { l10n.tr($0) } ?? "")
                }
                .padding(.leading, CommandPanelView.textColumnX)
                .padding(.trailing, CommandPanelView.buttonRowTrailing)
            }
        }
    }
}

struct CommandBarCopyReply: View {
    let text: String
    @State private var copied = false
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Button {
            SettingsCommandClipboard.writeToPasteboard(text)
            copied = true
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .inWindowHint(l10n.tr("bar.copy_reply.help"))
        .accessibilityLabel(l10n.tr(copied ? "bar.copy_reply.copied" : "bar.copy_reply.help"))
        .accessibilityHint(l10n.tr("bar.copy_reply.help"))
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copied = false
        }
    }
}

private struct CommandBarReply: View {
    let message: CommandPanelModel.Message
    let isClip: Bool
    var isStreaming = false

    var body: some View {
        CommandBarFadingScroll(maxHeight: CommandPanelView.replyMaxHeight, fade: 16, pinnedID: nil) {
            let body = isClip && message.text.hasPrefix("Astra: ") ? String(message.text.dropFirst(7)) : message.text
            Text(CommandPanelCommandText.attributed(body, baseSize: 15, cached: !isStreaming))
                .font(.system(size: 15))
                .foregroundStyle(.primary)
                .lineSpacing(4)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, CommandPanelView.sheetTextTrailing)
                .padding(.trailing, CommandPanelView.sheetTextTrailing)
                .id(message.id)
                .transition(.opacity)
        }
        .animation(.easeOut(duration: 0.14), value: message.id)
    }
}

/// Brief confirmation row shown in the expanded bar after clearing history and resetting context.
private struct CommandBarNewThreadNotice: View {
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.uiAccent)
            Text(l10n.tr("bar.resting.new_thread"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, CommandPanelView.leadingPadding)
        .frame(height: 28)
    }
}

/// The panel keeps the conversation in memory, oldest first, pinned to the newest.
private struct CommandBarHistory: View {
    @ObservedObject var model: CommandPanelModel
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let messages = model.shownMessages
        let newestErrorID = model.newestError?.id
        let streamingID = model.isWritingReply ? messages.last?.id : nil
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(l10n.tr("bar.history.title"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                CommandBarNewThreadButton(disabled: model.phase.isBusy) {
                    model.onNewConversation()
                }
            }
            .padding(.horizontal, CommandPanelView.sheetTextTrailing)
            CommandBarFadingScroll(maxHeight: CommandPanelView.historyMaxHeight, fade: 20, pinnedID: messages.last?.id) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                        let isNewestError = message.id == newestErrorID
                        let isUnknownCritical: Bool = {
                            if case .unknownCritical = model.errorKind { return true }
                            return false
                        }()
                        let isLimitNoSuccessor = isNewestError && model.errorKind == .limitNoSuccessor
                        let errorActions: CommandBarErrorActions? = (isNewestError && !isUnknownCritical)
                            ? CommandBarErrorActions(
                                retryInstruction: model.retryInstruction,
                                retryEnabled: model.checkingModelID == nil,
                                settingsTitle: isLimitNoSuccessor ? l10n.tr("limit.error.choose_successor") : nil,
                                settingsHintKey: isLimitNoSuccessor ? "limit.error.choose_successor_hint" : nil,
                                onRetry: { model.onRetry() },
                                onSettings: isLimitNoSuccessor
                                    ? { model.onOpenAISetupTarget(.limit) }
                                    : { model.onSettings() }
                            )
                            : nil
                        CommandBarHistoryItem(
                            message: message,
                            isStreaming: message.id == streamingID,
                            l10nRevision: l10n.revision,
                            actions: errorActions,
                            primarySettingsButton: isLimitNoSuccessor)
                            .equatable()
                            .padding(.top, index == 0 ? 0 : Self.spacing(after: messages[index - 1], before: message))
                            .id(message.id)
                    }
                }
            }
        }
    }

    /// Keep a question and its reply together.
    private static func spacing(after previous: CommandPanelModel.Message, before message: CommandPanelModel.Message) -> CGFloat {
        previous.role == .user && message.role != .user ? 8 : CommandPanelView.sheetSpacing
    }
}

/// Buttons on the newest error: run the task again, or open Settings (or the matching repair) to fix the provider.
private struct CommandBarErrorActions: Equatable {
    let retryInstruction: String?
    let retryEnabled: Bool
    var settingsTitle: String? = nil
    var settingsHintKey: String? = nil
    let onRetry: () -> Void
    let onSettings: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.retryInstruction == rhs.retryInstruction
            && lhs.retryEnabled == rhs.retryEnabled
            && lhs.settingsTitle == rhs.settingsTitle
            && lhs.settingsHintKey == rhs.settingsHintKey
    }
}

private struct CommandBarHistoryItem: View, Equatable {
    let message: CommandPanelModel.Message
    let isStreaming: Bool
    let l10nRevision: UInt64
    let actions: CommandBarErrorActions?
    var primarySettingsButton = false

    var body: some View {
        if message.role == .handover {
            CommandBarHandoverDivider(successorName: message.text)
                .padding(.leading, CommandPanelView.sheetTextTrailing + CommandPanelView.historyNameWidth + 10)
                .padding(.trailing, CommandPanelView.sheetTextTrailing)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Group {
                    switch message.role {
                    case .user: Text(L10n.tr(message.isSteer ? "bar.message.you_steer" : "bar.message.you")).foregroundStyle(.secondary)
                    case .agent: Text("Hyperglide").foregroundStyle(Color.uiAccent)
                    case .error: Text(L10n.tr("bar.message.error")).foregroundStyle(Color.red)
                    case .handover: EmptyView()
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .frame(width: CommandPanelView.historyNameWidth, alignment: .leading)
                VStack(alignment: .leading, spacing: 0) {
                    text
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let actions {
                        CommandBarErrorButtons(actions: actions, primarySettingsButton: primarySettingsButton)
                            .padding(.top, CommandPanelView.sheetSpacing)
                    }
                }
            }
            .padding(.horizontal, CommandPanelView.sheetTextTrailing)
        }
    }

    @ViewBuilder private var text: some View {
        switch message.role {
        case .user:
            Text(message.text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
        case .agent:
            Text(CommandPanelCommandText.attributed(message.text, baseSize: 14, cached: !isStreaming))
                .font(.system(size: 14))
                .foregroundStyle(.primary)
                .lineSpacing(3)
        case .error:
            Text(CommandPanelCommandText.attributed(message.text, baseSize: 13, cached: !isStreaming))
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .lineSpacing(2)
        case .handover:
            EmptyView()
        }
    }
}

/// "Continuing with: <successor>" divider rendered between tasks/turns in the history list.
struct CommandBarHandoverDivider: View {
    let successorName: String
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let label = l10n.format("limit.history.next", successorName)
        HStack(spacing: 10) {
            Rectangle()
                .fill(SettingsTheme.hairline)
                .frame(height: 1)
                .accessibilityHidden(true)
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .fixedSize()
            Rectangle()
                .fill(SettingsTheme.hairline)
                .frame(height: 1)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}

/// Remote access while it is on, with the button that ends it: the same words as under the orb.
struct CommandBarAccessRow: View {
    static let height: CGFloat = 36
    /// Room for it in either language, with eight hours left.
    static let leastWidth: CGFloat = 288

    let minutes: Int?
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        HStack(spacing: 0) {
            Image(systemName: RemoteAccessSign.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.uiSoft)
                .frame(width: CommandPanelView.glyphWidth).padding(.trailing, CommandPanelView.glyphGap).accessibilityHidden(true)
            OrbAccessRow.text(minutes: minutes).layoutPriority(1)
            Spacer(minLength: CommandPanelView.controlGap)
            CommandBarTextButton(title: l10n.tr("remote.turn_off"), prominent: false, action: action)
                .accessibilityLabel(l10n.tr("remote.turn_off.a11y"))
        }
        .padding(.leading, CommandPanelView.leadingPadding)
        .padding(.trailing, CommandPanelView.controlTrailing)
        .frame(height: Self.height)
        .overlay(alignment: .top) { Rectangle().fill(SettingsTheme.hairline).frame(height: 1).accessibilityHidden(true) }
        .accessibilityElement(children: .contain)
    }
}

/// Subtle footer row naming the active plan-limit substitute (under controls, above History when shown).
struct CommandBarSubstitutionRow: View {
    let text: String
    let hybrid: Bool
    var hasSheetBelow = false
    var symbol = "arrow.turn.down.right"

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, hybrid ? 21 : CommandPanelView.textColumnX)
        .padding(.trailing, hybrid ? 21 : CommandPanelView.sheetTextTrailing)
        .padding(.bottom, hasSheetBelow ? CommandPanelView.sheetSpacing : (hybrid ? 14 : 12))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

private struct CommandBarErrorButtons: View {
    let actions: CommandBarErrorActions
    /// When true, renders "Try again" as secondary on the left and the settings/repair button as prominent on the right.
    var primarySettingsButton = false
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let settingsTitle = actions.settingsTitle ?? l10n.tr("bar.error.settings")
        HStack(spacing: CommandPanelView.controlGap) {
            Spacer(minLength: 0)
            if primarySettingsButton {
                if actions.retryInstruction != nil {
                    CommandBarTextButton(title: l10n.tr("bar.error.try_again"), prominent: false) { actions.onRetry() }
                        .disabled(!actions.retryEnabled)
                        .inWindowHint(l10n.tr("bar.error.try_again_hint"))
                }
                CommandBarTextButton(title: settingsTitle, prominent: true) { actions.onSettings() }
                    .accessibilityLabel(settingsTitle)
                    .accessibilityHint(actions.settingsHintKey.map { l10n.tr($0) } ?? "")
            } else {
                CommandBarTextButton(title: settingsTitle, prominent: false) { actions.onSettings() }
                    .accessibilityLabel(settingsTitle)
                    .accessibilityHint(actions.settingsHintKey.map { l10n.tr($0) } ?? "")
                if actions.retryInstruction != nil {
                    CommandBarTextButton(title: l10n.tr("bar.error.try_again"), prominent: true) { actions.onRetry() }
                        .disabled(!actions.retryEnabled)
                        .inWindowHint(l10n.tr("bar.error.try_again_hint"))
                }
            }
        }
        .padding(.trailing, CommandPanelView.buttonRowTrailing)
    }
}

/// The error message in primary text (only the glyph is red), then Settings… (or the matching repair) and Try Again.
private struct CommandBarErrorBody: View {
    @ObservedObject var model: CommandPanelModel
    let message: CommandPanelModel.Message
    @ObservedObject private var l10n = AppLocalization.shared

    private var repairAction: (title: String, hintKey: String?, action: () -> Void)? {
        guard model.checkingModelID == nil,
              let rawHint = model.setupHint,
              let rawTitle = model.setupHintActionTitle,
              let onRepair = model.onSetupHintAction else { return nil }
        let hint = rawHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hint.isEmpty, !title.isEmpty else { return nil }
        let astraBlocked = AstraClipPolicy.errorText(AstraClipPolicy.Blocked(message: hint))
        guard message.text == hint || message.text == astraBlocked else { return nil }
        return (title, model.setupHintActionHintKey, onRepair)
    }

    var body: some View {
        let isUnknownCritical: Bool = {
            if case .unknownCritical = model.errorKind { return true }
            return false
        }()
        let isLimitNoSuccessor = model.errorKind == .limitNoSuccessor
        let repair = repairAction
        VStack(alignment: .leading, spacing: 0) {
            Text(CommandPanelCommandText.attributed(message.text, baseSize: 13, cached: true))
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .lineSpacing(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, CommandPanelView.textColumnX)
                .padding(.trailing, CommandPanelView.sheetTextTrailing)
            if !isUnknownCritical {
                CommandBarErrorButtons(
                    actions: CommandBarErrorActions(
                        retryInstruction: model.retryInstruction,
                        retryEnabled: model.checkingModelID == nil,
                        settingsTitle: isLimitNoSuccessor ? l10n.tr("limit.error.choose_successor") : repair?.title,
                        settingsHintKey: isLimitNoSuccessor ? "limit.error.choose_successor_hint" : repair?.hintKey,
                        onRetry: { model.onRetry() },
                        onSettings: isLimitNoSuccessor
                            ? { model.onOpenAISetupTarget(.limit) }
                            : (repair?.action ?? { model.onSettings() })
                    ),
                    primarySettingsButton: isLimitNoSuccessor
                )
                .padding(.top, 14)
            }
        }
        .padding(.bottom, CommandPanelView.sheetBottom)
    }
}

/// Single source of truth for spacing and column geometry across every confirmation card family
/// (action, AI question, chat message, recording start, Apple Speech consent).
private enum ConsentCardMetrics {
    static let inset: CGFloat = 20
    static let textLeading: CGFloat = inset + CommandPanelView.glyphWidth + CommandPanelView.glyphGap
    static let titleToBadgeGap: CGFloat = 6
    static let titleToFirstGroup: CGFloat = 14
    static let rowGap: CGFloat = 8
    static let groupGap: CGFloat = 16
    static let fileRowGap: CGFloat = 6
    static let folderToListGap: CGFloat = 8
    static let contentToScopeGap: CGFloat = 16
    static let scopeToButtonsGap: CGFloat = 14
    static let buttonsToSteerGap: CGFloat = 18
    static let columnGap: CGFloat = 10
    static let maxLabelWidth: CGFloat = 140
    /// Three lines of 14 pt body copy: minimum readable body height before pinned warnings/target join the scroll area.
    static let minPinnedBodyHeight: CGFloat = 60
    /// Steer strip below the hairline divider (1 pt line + 44 pt field row).
    static let steerChromeHeight: CGFloat = CommandPanelView.rowHeight + 1
}

private struct CommandBarConfirm: View {
    let confirmationID: UUID
    let question: String
    let prompt: ConsentPrompt?
    let source: ConsentSource
    let panelIsKey: Bool
    let inputIsEmpty: Bool
    /// Escape declines while the panel has keyboard focus.
    let showsEscapeKey: Bool
    /// Return approves only while the panel has keyboard focus and the steer field is empty.
    let showsReturnKey: Bool
    /// Stop button shows on the question row while a task is busy (e.g. `.confirming`), in calm neutral style.
    let showsStop: Bool
    let answer: ConsentAnswer
    let focus: ConfirmationButton?
    let attemptRefused: Bool
    var voiceRefusal: String? = nil
    let privateInCapture: Bool
    let maxCardHeight: CGFloat
    let onStop: () -> Void
    let onMinimize: () -> Void
    let onAnswer: (UUID, Bool) -> Void
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var headerHeight: CGFloat = 0
    @State private var metaHeight: CGFloat = 0
    @State private var unstructuredMetaHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @State private var actionRowWidth: CGFloat = 0
    @State private var buttonsWidth: CGFloat = 0
    /// VoiceOver goes along with Tab, so it reads the button Space would press.
    @AccessibilityFocusState private var spokenFocus: ConfirmationButton?

    private static func measureLabel(_ text: String, size: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: size, weight: .regular)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    private func labelColumnWidth(for sections: ConsentPromptSections) -> CGFloat {
        var maxWidth: CGFloat = 0
        func include(_ label: String, size: CGFloat) {
            guard !label.isEmpty else { return }
            maxWidth = max(maxWidth, Self.measureLabel(label, size: size))
        }
        for item in sections.fixedTarget {
            let isPrimary = item.role == .detail || item.role == .element || item.role == .conversation
            include(item.displayLabel, size: isPrimary ? 13 : 12.5)
        }
        if sections.pinnedFolder != nil || sections.inlineCommonFolder != nil {
            include(l10n.tr("risk.consent.label.folder"), size: 12.5)
        }
        for item in sections.recipients {
            include(item.displayLabel, size: 13)
        }
        for item in sections.summaryFields {
            include(item.displayLabel, size: 13)
        }
        if !sections.files.isEmpty {
            let key = sections.files.count == 1 ? "risk.consent.label.file" : "risk.consent.label.files"
            include(l10n.tr(key), size: 13)
        }
        for item in sections.technical {
            include(item.displayLabel, size: 11.5)
        }
        guard maxWidth > 0 else { return 0 }
        // Add 2 pt buffer so subpixel rounding never wraps a measured label.
        return min(ConsentCardMetrics.maxLabelWidth, maxWidth + 2)
    }

    private var structuredMiddleBudget: CGFloat {
        guard maxCardHeight.isFinite else { return .infinity }
        let header = headerHeight > 0 ? headerHeight : 40
        let footer = footerHeight > 0 ? footerHeight : 96
        let outerChrome: CGFloat = ConsentCardMetrics.inset + header + footer + ConsentCardMetrics.steerChromeHeight
        return max(0, maxCardHeight - outerChrome)
    }

    private func scrollsMetaWithBody(for sections: ConsentPromptSections) -> Bool {
        guard sections.hasMeta, maxCardHeight.isFinite else { return false }
        if sections.hasScrollableContent {
            let scrollTopGap = (sections.pinnedFolder != nil && sections.startsWithFiles)
                ? ConsentCardMetrics.folderToListGap
                : ConsentCardMetrics.groupGap
            // Reserve top gap below title + gap above scroll + 5 pt hairline.
            return (structuredMiddleBudget - metaHeight - (ConsentCardMetrics.titleToFirstGroup + scrollTopGap + 5)) < ConsentCardMetrics.minPinnedBodyHeight
        }
        return (metaHeight + ConsentCardMetrics.titleToFirstGroup) > structuredMiddleBudget
    }

    private func structuredScrollMaxHeight(for sections: ConsentPromptSections, scrollsMeta: Bool) -> CGFloat {
        guard maxCardHeight.isFinite else { return CommandPanelView.confirmMaxHeight }
        let available: CGFloat
        if scrollsMeta || !sections.hasMeta {
            // Reserve top gap below title + 5 pt hairline.
            available = max(40, structuredMiddleBudget - (ConsentCardMetrics.titleToFirstGroup + 5))
        } else {
            let scrollTopGap = (sections.pinnedFolder != nil && sections.startsWithFiles)
                ? ConsentCardMetrics.folderToListGap
                : ConsentCardMetrics.groupGap
            available = max(
                ConsentCardMetrics.minPinnedBodyHeight,
                structuredMiddleBudget - metaHeight - (ConsentCardMetrics.titleToFirstGroup + scrollTopGap + 5)
            )
        }
        return min(available, CommandPanelView.confirmMaxHeight)
    }

    private var unstructuredScrollMaxHeight: CGFloat {
        guard maxCardHeight.isFinite else { return CommandPanelView.confirmMaxHeight }
        let footer = footerHeight > 0 ? footerHeight : 96
        let chrome: CGFloat = ConsentCardMetrics.inset + unstructuredMetaHeight + footer + ConsentCardMetrics.steerChromeHeight + 5
        return min(max(32, maxCardHeight - chrome), CommandPanelView.confirmMaxHeight)
    }

    private var buttonTitle: String { l10n.tr(answer.button.localizationKey) }

    /// Mentions Return only when Return will actually approve right now (same condition as `↩`).
    private var refusedText: String {
        if showsReturnKey {
            return l10n.format("bar.confirm.attempt_refused", buttonTitle)
        }
        if panelIsKey && inputIsEmpty {
            return l10n.format("bar.confirm.attempt_refused_no_return", buttonTitle)
        }
        return l10n.format("bar.confirm.attempt_refused_click_only", buttonTitle)
    }

    private var scopeAttributedText: AttributedString {
        let full = l10n.format("bar.confirm.scope_note", String(Int(CommandPanelController.confirmTimeout)))
        var result = AttributedString(full)
        result.font = .system(size: 11.5, weight: .regular)
        result.foregroundColor = SettingsTheme.inkSecondary
        let lead = l10n.tr("bar.confirm.one_time_badge") + "."
        if let range = result.range(of: lead) {
            result[range].font = .system(size: 11.5, weight: .medium)
            result[range].foregroundColor = SettingsTheme.ink
        }
        return result
    }

    private var stacksRefusalAboveButtons: Bool {
        actionRowWidth > 0 && buttonsWidth > 0 && (actionRowWidth - buttonsWidth - 10) < 160
    }

    var body: some View {
        let sections = prompt.map(ConsentPromptSections.init(prompt:))
        let columnWidth = sections.map(labelColumnWidth(for:)) ?? 0
        VStack(alignment: .leading, spacing: 0) {
            if let prompt, let sections {
                let hasMeta = sections.hasMeta
                let scrollsMeta = scrollsMetaWithBody(for: sections)
                let scrollLimit = structuredScrollMaxHeight(for: sections, scrollsMeta: scrollsMeta)
                let scrollGap = (sections.pinnedFolder != nil && sections.startsWithFiles)
                    ? ConsentCardMetrics.folderToListGap
                    : ConsentCardMetrics.groupGap

                structuredHeader(prompt: prompt)
                    .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { headerHeight = $0 }

                if scrollsMeta {
                    CommandBarConfirmScroll(maxHeight: scrollLimit) {
                        VStack(alignment: .leading, spacing: 0) {
                            metaBlock(sections: sections, labelColumnWidth: columnWidth)
                            if sections.hasScrollableContent {
                                CommandBarStructuredScrollBody(sections: sections, labelColumnWidth: columnWidth)
                                    .padding(.top, scrollGap)
                            }
                        }
                    }
                    .padding(.top, ConsentCardMetrics.titleToFirstGroup)
                    .padding(.leading, ConsentCardMetrics.textLeading)
                    .padding(.trailing, ConsentCardMetrics.inset)
                } else {
                    if hasMeta {
                        metaBlock(sections: sections, labelColumnWidth: columnWidth)
                            .padding(.top, ConsentCardMetrics.titleToFirstGroup)
                            .padding(.leading, ConsentCardMetrics.textLeading)
                            .padding(.trailing, ConsentCardMetrics.inset)
                    }

                    if sections.hasScrollableContent {
                        CommandBarConfirmScroll(maxHeight: scrollLimit) {
                            CommandBarStructuredScrollBody(sections: sections, labelColumnWidth: columnWidth)
                        }
                        .padding(.top, hasMeta ? scrollGap : ConsentCardMetrics.titleToFirstGroup)
                        .padding(.leading, ConsentCardMetrics.textLeading)
                        .padding(.trailing, ConsentCardMetrics.inset)
                    }
                }
            } else {
                unstructuredBody
            }

            VStack(alignment: .leading, spacing: ConsentCardMetrics.scopeToButtonsGap) {
                Text(scopeAttributedText)
                    .lineSpacing(1.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, ConsentCardMetrics.textLeading)
                    .padding(.trailing, ConsentCardMetrics.inset)

                actionRow
                    .padding(.leading, ConsentCardMetrics.textLeading)
                    .padding(.trailing, ConsentCardMetrics.inset)
            }
            .padding(.top, ConsentCardMetrics.contentToScopeGap)
            .padding(.bottom, ConsentCardMetrics.buttonsToSteerGap)
            .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { footerHeight = $0 }
        }
        .padding(.top, ConsentCardMetrics.inset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("bar.headline.confirm"))
        .onChange(of: focus) { _, button in
            if let button { spokenFocus = button }
        }
        .onChange(of: attemptRefused) { _, refused in
            if refused {
                AccessibilityNotification.Announcement(refusedText).post()
            }
        }
    }

    private var noticeGlyph: some View {
        Image(systemName: "questionmark.circle.fill")
            .font(.system(size: 16))
            .foregroundStyle(Color.uiNotice)
            .frame(width: CommandPanelView.glyphWidth)
            .padding(.top, 2)
            .padding(.leading, ConsentCardMetrics.inset)
            .padding(.trailing, CommandPanelView.glyphGap)
            .accessibilityHidden(true)
    }

    private var headerControls: some View {
        HStack(spacing: 6) {
            if showsStop {
                CommandBarQuietStopButton(action: onStop)
            }
            CommandBarQuietMinimizeButton(action: onMinimize)
        }
        .fixedSize()
        .padding(.leading, 8)
    }

    private func structuredHeader(prompt: ConsentPrompt) -> some View {
        HStack(alignment: .top, spacing: 0) {
            noticeGlyph
            VStack(alignment: .leading, spacing: ConsentCardMetrics.titleToBadgeGap) {
                Text(verbatim: prompt.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                if privateInCapture {
                    privateNotice
                }
            }
            headerControls
        }
        .padding(.trailing, ConsentCardMetrics.inset)
    }

    private func metaBlock(sections: ConsentPromptSections, labelColumnWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !sections.warnings.isEmpty {
                warningsBlock(sections.warnings)
            }
            if !sections.fixedTarget.isEmpty {
                fixedTargetBlock(sections.fixedTarget, labelColumnWidth: labelColumnWidth)
                    .padding(.top, sections.warnings.isEmpty ? 0 : ConsentCardMetrics.groupGap)
            }
            if let folder = sections.pinnedFolder {
                CommandBarLabeledRow(
                    label: l10n.tr("risk.consent.label.folder"),
                    value: folder,
                    labelColumnWidth: labelColumnWidth,
                    labelSize: 12.5,
                    valueSize: 12.5,
                    valueWeight: .regular,
                    valueColor: SettingsTheme.inkSecondary
                )
                .padding(.top, (sections.warnings.isEmpty && sections.fixedTarget.isEmpty) ? 0 : ConsentCardMetrics.groupGap)
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { metaHeight = $0 }
    }

    private var unstructuredBody: some View {
        let sanitized = ConsentGuard.sanitizeDisplay(question, preserveNewlines: true)
        let isShortHeading = !sanitized.text.contains("\n") && sanitized.text.count <= 140
        let showsAICaption = source == .model
        let hasUnstructuredMeta = showsAICaption || privateInCapture || sanitized.removedHidden
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                noticeGlyph
                CommandBarConfirmScroll(maxHeight: unstructuredScrollMaxHeight) {
                    Text(verbatim: sanitized.text)
                        .font(.system(size: isShortHeading ? 15 : 14, weight: isShortHeading ? .semibold : .regular))
                        .foregroundStyle(SettingsTheme.ink)
                        .lineSpacing(isShortHeading ? 2 : 3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                }
                headerControls
            }
            .padding(.trailing, ConsentCardMetrics.inset)

            if hasUnstructuredMeta {
                VStack(alignment: .leading, spacing: ConsentCardMetrics.titleToBadgeGap) {
                    if showsAICaption {
                        Text(l10n.tr("bar.confirm.from_ai"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                    }
                    if privateInCapture {
                        privateNotice
                    }
                    if sanitized.removedHidden {
                        warningRow(l10n.tr("risk.consent.line.hidden_chars"))
                            .padding(.top, (showsAICaption || privateInCapture) ? (ConsentCardMetrics.titleToFirstGroup - ConsentCardMetrics.titleToBadgeGap) : 0)
                    }
                }
                .padding(.top, ConsentCardMetrics.titleToBadgeGap)
                .padding(.leading, ConsentCardMetrics.textLeading)
                .padding(.trailing, ConsentCardMetrics.inset)
                .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { unstructuredMetaHeight = $0 }
            }
        }
    }

    private func warningsBlock(_ warnings: [ConsentPrompt.Item]) -> some View {
        VStack(alignment: .leading, spacing: ConsentCardMetrics.rowGap) {
            ForEach(Array(warnings.enumerated()), id: \.offset) { _, item in
                warningRow(item.value)
            }
        }
    }

    private func warningRow(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(SettingsTheme.ink)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(SettingsTheme.ink)
                .lineSpacing(1.5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func fixedTargetBlock(_ items: [ConsentPrompt.Item], labelColumnWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: ConsentCardMetrics.rowGap) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                let isPrimaryTarget = item.role == .detail || item.role == .element || item.role == .conversation
                CommandBarLabeledRow(
                    label: item.displayLabel,
                    value: item.value,
                    labelColumnWidth: labelColumnWidth,
                    labelSize: isPrimaryTarget ? 13 : 12.5,
                    valueSize: isPrimaryTarget ? 13 : 12.5,
                    valueWeight: isPrimaryTarget ? .semibold : .regular,
                    valueColor: isPrimaryTarget ? SettingsTheme.ink : SettingsTheme.inkSecondary
                )
            }
        }
    }

    private var privateNotice: some View {
        HStack(spacing: 5) {
            Image(systemName: "eye.slash.fill")
                .font(.system(size: 11))
                .accessibilityHidden(true)
            Text(l10n.tr("bar.confirm.private_badge"))
                .font(.system(size: 11.5))
        }
        .foregroundStyle(SettingsTheme.inkSecondary)
        .accessibilityElement(children: .combine)
    }

    private var actionRow: some View {
        Group {
            if stacksRefusalAboveButtons {
                VStack(alignment: .leading, spacing: 8) {
                    refusalSlot
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        buttonsPair
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    refusalSlot
                    buttonsPair
                }
                .frame(minHeight: 32)
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { actionRowWidth = $0 }
    }

    private var refusalSlot: some View {
        let withReturn = l10n.format("bar.confirm.attempt_refused", buttonTitle)
        let tabSpace = l10n.format("bar.confirm.attempt_refused_no_return", buttonTitle)
        let clickOnly = l10n.format("bar.confirm.attempt_refused_click_only", buttonTitle)
        return ZStack(alignment: .leading) {
            // Invisible sizing ghosts of all variants reserve the tallest height from the start.
            CommandBarAttemptRefusedNote(text: withReturn)
                .opacity(0)
                .accessibilityHidden(true)
            CommandBarAttemptRefusedNote(text: tabSpace)
                .opacity(0)
                .accessibilityHidden(true)
            CommandBarAttemptRefusedNote(text: clickOnly)
                .opacity(0)
                .accessibilityHidden(true)
            if let voiceRefusal {
                CommandBarAttemptRefusedNote(text: voiceRefusal, symbol: "mic.fill")
            } else if attemptRefused {
                CommandBarAttemptRefusedNote(text: refusedText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var buttonsPair: some View {
        HStack(spacing: CommandPanelView.controlGap) {
            cancelButton.fixedSize()
            continueButton.fixedSize()
        }
        .fixedSize()
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { buttonsWidth = $0 }
    }

    @ViewBuilder
    private func focusRing(_ button: ConfirmationButton) -> some View {
        if focus == button {
            RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                .strokeBorder(Color.uiAccent, lineWidth: 2)
                .padding(-4)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var cancelButton: some View {
        CommandBarTextButton(title: l10n.tr("bar.confirm.cancel"), prominent: false,
                             key: "esc", showsKey: showsEscapeKey) {
            onAnswer(confirmationID, false)
        }
        .accessibilityLabel(l10n.tr("bar.confirm.cancel"))
        .accessibilityHint(l10n.tr("bar.confirm.cancel_hint"))
        .accessibilityFocused($spokenFocus, equals: .cancel)
        .overlay(focusRing(.cancel))
    }

    private var continueButton: some View {
        let isDelete = answer.button == .delete
        let reservesReturn = answer.allowsReturn && focus != .cancel
        return CommandBarTextButton(title: l10n.tr(answer.button.localizationKey),
                                    prominent: !isDelete,
                                    role: isDelete ? .destructive : nil,
                                    key: reservesReturn ? "↩" : nil,
                                    showsKey: showsReturnKey) {
            onAnswer(confirmationID, true)
        }
        .accessibilityLabel(l10n.tr(answer.button.localizationKey))
        .accessibilityHint(l10n.tr(showsReturnKey ? "bar.confirm.continue_hint" : "bar.confirm.continue_hint_no_return"))
        .accessibilityFocused($spokenFocus, equals: .approve)
        .overlay(focusRing(.approve))
    }
}

/// Calm neutral Stop button shown on the right side of the confirmation heading row while a task runs.
private struct CommandBarQuietStopButton: View {
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        CommandBarHoverReader { hovered in
            Button(action: action) {
                HStack(spacing: 4) {
                    Image(systemName: "stop.fill").font(.system(size: 8, weight: .bold))
                    Text(l10n.tr("bar.stop.button")).font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(hovered ? SettingsTheme.ink : SettingsTheme.inkSecondary)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(Capsule().fill(Color.primary.opacity(hovered ? 0.12 : 0.06)))
                .contentShape(Capsule())
            }
            .buttonStyle(CommandBarPressStyle())
        }
        .accessibilityLabel(l10n.tr("bar.stop.a11y"))
    }
}

/// Calm neutral minimize button shown on the right side of confirmation and Apple Speech heading rows.
private struct CommandBarQuietMinimizeButton: View {
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        CommandBarHoverReader { hovered in
            Button(action: action) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(hovered ? SettingsTheme.ink : SettingsTheme.inkSecondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.primary.opacity(hovered ? 0.12 : 0.06)))
                    .contentShape(Circle())
            }
            .buttonStyle(CommandBarPressStyle())
        }
        .accessibilityLabel(l10n.tr("bar.minimize.a11y"))
    }
}

/// Single labeled row with a shared label column width so values align vertically across the whole card.
private struct CommandBarLabeledRow: View {
    let label: String
    let value: String
    let labelColumnWidth: CGFloat
    var labelSize: CGFloat = 13
    var valueSize: CGFloat = 13
    var valueWeight: Font.Weight = .regular
    var valueColor: Color = SettingsTheme.ink

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: ConsentCardMetrics.columnGap) {
            Text(verbatim: label)
                .font(.system(size: labelSize))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .frame(width: labelColumnWidth, alignment: .leading)
            Text(verbatim: value)
                .font(.system(size: valueSize, weight: valueWeight))
                .foregroundStyle(valueColor)
                .lineSpacing(1.5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Keep label and value as separate AX children so layout checks can verify the shared value left edge.
        .accessibilityElement(children: .contain)
    }
}

/// Exhaustively routes every `ConsentPrompt.Role` into its visual slot so a future role cannot be silently dropped.
private struct ConsentPromptSections {
    var warnings: [ConsentPrompt.Item] = []
    var fixedTarget: [ConsentPrompt.Item] = []
    var recipients: [ConsentPrompt.Item] = []
    var summaryFields: [ConsentPrompt.Item] = []
    var files: [ConsentPrompt.Item] = []
    var fileDisplays: [ConsentFileDisplay] = []
    var commonFolder: String?
    var pinnedFolder: String?
    var inlineCommonFolder: String?
    var contents: [ConsentPrompt.Item] = []
    var otherFields: [ConsentPrompt.Item] = []
    var notes: [ConsentPrompt.Item] = []
    var technical: [ConsentPrompt.Item] = []

    var hasMeta: Bool {
        !warnings.isEmpty || !fixedTarget.isEmpty || pinnedFolder != nil
    }

    var startsWithFiles: Bool {
        recipients.isEmpty && summaryFields.isEmpty && !files.isEmpty
    }

    var hasScrollableContent: Bool {
        !recipients.isEmpty || !summaryFields.isEmpty || !files.isEmpty || !contents.isEmpty
            || !otherFields.isEmpty || !notes.isEmpty || !technical.isEmpty
    }

    init(prompt: ConsentPrompt) {
        var details: [ConsentPrompt.Item] = []
        var elements: [ConsentPrompt.Item] = []
        var conversations: [ConsentPrompt.Item] = []
        var sites: [ConsentPrompt.Item] = []
        var apps: [ConsentPrompt.Item] = []
        var windows: [ConsentPrompt.Item] = []
        var defaultButtons: [ConsentPrompt.Item] = []

        for item in prompt.items {
            switch item.role {
            case .dialogWarning, .incompleteWarning, .conversationUnknown, .hiddenCharsWarning:
                warnings.append(item)
            case .detail:
                details.append(item)
            case .element:
                elements.append(item)
            case .conversation:
                conversations.append(item)
            case .site:
                sites.append(item)
            case .app:
                apps.append(item)
            case .window:
                windows.append(item)
            case .field(let kind):
                switch kind {
                case .recipient, .object:
                    recipients.append(item)
                case .amount, .extent, .subject, .attachment:
                    summaryFields.append(item)
                case .file:
                    files.append(item)
                case .content:
                    contents.append(item)
                case .other:
                    if item.sublabel == ConsentGuard.defaultButtonLabel {
                        defaultButtons.append(item)
                    } else {
                        otherFields.append(item)
                    }
                }
            case .note:
                notes.append(item)
            }
        }

        fileDisplays = files.map { ConsentFileDisplay.split($0.value) }
        commonFolder = ConsentFileDisplay.commonFolder(for: fileDisplays)

        if prompt.isChatMessageSend {
            // Known web chat message send: conversation, site, and app are the pinned target;
            // "Shortcut return", element, window, and default-button sit in technical details at the bottom.
            fixedTarget = conversations + sites + apps
            technical = details + elements + windows + defaultButtons
            inlineCommonFolder = commonFolder
        } else if prompt.isFileDeletion {
            // Finder deletion: title names the item(s); shared folder stays pinned above the scrolling file list;
            // shortcut detail, app, window, and default-button sit in technical details at the bottom.
            fixedTarget = elements + conversations + sites
            pinnedFolder = commonFolder
            technical = details + apps + windows + defaultButtons
        } else {
            // All other actions (open URL, click, delete button, pay, type, set...): action detail and target element
            // stay pinned at the top BEFORE any page fields so they can never scroll out of view.
            fixedTarget = details + elements + conversations + sites + apps
            technical = windows + defaultButtons
            inlineCommonFolder = commonFolder
        }
    }
}

/// Scroll wrapper for confirmation cards: grows up to `maxHeight`, adds a 12 pt bottom fade and a
/// hairline separator below only when content overflows so the user can tell there is more to read.
private struct CommandBarConfirmScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var contentHeight: CGFloat = 0
    @State private var showTopFade = false
    @State private var showBottomFade = false
    private let space = "commandBarConfirmScroll"
    private let fade: CGFloat = 12

    var body: some View {
        let overflows = contentHeight > maxHeight
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.vertical) {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { contentHeight = $0 }
                    .onGeometryChange(for: CommandBarFadingScroll<EmptyView>.Edges.self, of: { proxy in
                        CommandBarFadingScroll<EmptyView>.edges(
                            offset: proxy.frame(in: .named(space)).minY,
                            contentHeight: proxy.size.height,
                            maxHeight: maxHeight
                        )
                    }) { edges in
                        if showTopFade != edges.top { showTopFade = edges.top }
                        if showBottomFade != edges.bottom { showBottomFade = edges.bottom }
                    }
            }
            .coordinateSpace(name: space)
            .scrollIndicators(overflows ? .automatic : .never)
            .scrollDisabled(!overflows)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(contentHeight, 1), maxHeight))
            .mask {
                VStack(spacing: 0) {
                    if overflows && showTopFade {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: fade)
                    }
                    Color.black
                    if overflows && showBottomFade {
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: fade)
                    }
                }
            }

            if overflows {
                Rectangle()
                    .fill(SettingsTheme.hairline)
                    .frame(height: 1)
                    .padding(.top, 4)
            }
        }
    }
}

/// Scrollable structured body below the pinned warnings and target block: recipients first, summary fields
/// and files next, then content and other fields/notes, then separate labeled technical rows (11.5 pt `inkSecondary`).
private struct CommandBarStructuredScrollBody: View {
    let sections: ConsentPromptSections
    let labelColumnWidth: CGFloat
    @ObservedObject private var l10n = AppLocalization.shared

    private var hasBeforeFiles: Bool {
        !sections.recipients.isEmpty || !sections.summaryFields.isEmpty
    }

    private var hasBeforeContent: Bool {
        hasBeforeFiles || !sections.files.isEmpty
    }

    private var hasBeforeOther: Bool {
        hasBeforeContent || !sections.contents.isEmpty
    }

    private var hasBeforeTechnical: Bool {
        hasBeforeOther || !sections.otherFields.isEmpty || !sections.notes.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !sections.recipients.isEmpty {
                VStack(alignment: .leading, spacing: ConsentCardMetrics.rowGap) {
                    ForEach(Array(sections.recipients.enumerated()), id: \.offset) { _, item in
                        CommandBarLabeledRow(
                            label: item.displayLabel,
                            value: item.value,
                            labelColumnWidth: labelColumnWidth,
                            valueWeight: .semibold
                        )
                    }
                }
            }

            summarySection(topPadding: !sections.recipients.isEmpty ? ConsentCardMetrics.rowGap : 0)

            if !sections.fileDisplays.isEmpty {
                ConsentFileListSection(
                    files: sections.fileDisplays,
                    inlineCommonFolder: sections.inlineCommonFolder,
                    showsPerRowFolder: sections.commonFolder == nil,
                    labelColumnWidth: labelColumnWidth,
                    folderLabel: l10n.tr("risk.consent.label.folder"),
                    filesLabel: l10n.tr(sections.fileDisplays.count == 1 ? "risk.consent.label.file" : "risk.consent.label.files")
                )
                .padding(.top, hasBeforeFiles ? ConsentCardMetrics.groupGap : 0)
            }

            contentSection(topPadding: hasBeforeContent ? ConsentCardMetrics.groupGap : 0)

            if !sections.otherFields.isEmpty || !sections.notes.isEmpty {
                VStack(alignment: .leading, spacing: ConsentCardMetrics.groupGap) {
                    ForEach(Array(sections.otherFields.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: ConsentCardMetrics.rowGap) {
                            Text(verbatim: item.displayLabel)
                                .font(.system(size: 11.5))
                                .foregroundStyle(SettingsTheme.inkSecondary)
                            Text(verbatim: item.value)
                                .font(.system(size: 13))
                                .foregroundStyle(SettingsTheme.ink)
                                .lineSpacing(2)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    ForEach(Array(sections.notes.enumerated()), id: \.offset) { _, item in
                        Text(verbatim: item.value)
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsTheme.ink)
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.top, hasBeforeOther ? ConsentCardMetrics.groupGap : 0)
            }

            if !sections.technical.isEmpty {
                VStack(alignment: .leading, spacing: ConsentCardMetrics.rowGap) {
                    ForEach(Array(sections.technical.enumerated()), id: \.offset) { _, item in
                        CommandBarLabeledRow(
                            label: item.displayLabel,
                            value: item.value,
                            labelColumnWidth: labelColumnWidth,
                            labelSize: 11.5,
                            valueSize: 11.5,
                            valueWeight: .medium,
                            valueColor: SettingsTheme.inkSecondary
                        )
                    }
                }
                .padding(.top, hasBeforeTechnical ? ConsentCardMetrics.groupGap : 0)
            }
        }
    }

    @ViewBuilder
    private func summarySection(topPadding: CGFloat) -> some View {
        if !sections.summaryFields.isEmpty {
            VStack(alignment: .leading, spacing: ConsentCardMetrics.rowGap) {
                ForEach(Array(sections.summaryFields.enumerated()), id: \.offset) { _, item in
                    CommandBarLabeledRow(
                        label: item.displayLabel,
                        value: item.value,
                        labelColumnWidth: labelColumnWidth,
                        valueWeight: item.role == .field(.subject) ? .medium : .semibold
                    )
                }
            }
            .padding(.top, topPadding)
        }
    }

    @ViewBuilder
    private func contentSection(topPadding: CGFloat) -> some View {
        if !sections.contents.isEmpty {
            VStack(alignment: .leading, spacing: ConsentCardMetrics.groupGap) {
                ForEach(Array(sections.contents.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: ConsentCardMetrics.rowGap) {
                        Text(verbatim: item.displayLabel)
                            .font(.system(size: 11.5))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                        Text(verbatim: item.value)
                            .font(.system(size: 14))
                            .foregroundStyle(SettingsTheme.ink)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(.top, topPadding)
        }
    }
}

/// Renders every file item in the confirmation card with aligned names, shared or per-row dimmed folders,
/// middle truncation for long names, and the full path preserved in an in-window hint and for VoiceOver.
private struct ConsentFileListSection: View {
    let files: [ConsentFileDisplay]
    let inlineCommonFolder: String?
    let showsPerRowFolder: Bool
    let labelColumnWidth: CGFloat
    let folderLabel: String
    let filesLabel: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let folder = inlineCommonFolder {
                CommandBarLabeledRow(
                    label: folderLabel,
                    value: folder,
                    labelColumnWidth: labelColumnWidth,
                    labelSize: 12.5,
                    valueSize: 12.5,
                    valueWeight: .regular,
                    valueColor: SettingsTheme.inkSecondary
                )
                .padding(.bottom, ConsentCardMetrics.folderToListGap)
            }
            VStack(alignment: .leading, spacing: ConsentCardMetrics.fileRowGap) {
                ForEach(Array(files.enumerated()), id: \.offset) { index, file in
                    ConsentFileRowView(
                        label: index == 0 ? filesLabel : "",
                        display: file,
                        labelColumnWidth: labelColumnWidth,
                        showsFolder: showsPerRowFolder
                    )
                }
            }
        }
    }
}

private struct ConsentFileRowView: View {
    let label: String
    let display: ConsentFileDisplay
    let labelColumnWidth: CGFloat
    let showsFolder: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: ConsentCardMetrics.columnGap) {
            if label.isEmpty {
                Color.clear
                    .frame(width: labelColumnWidth, height: 1)
                    .accessibilityHidden(true)
            } else {
                Text(verbatim: label)
                    .font(.system(size: 13))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .frame(width: labelColumnWidth, alignment: .leading)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: display.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if showsFolder, let folder = display.folder {
                    Text(verbatim: folder)
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .inWindowHintsDisabled(false)
            .inWindowHint(display.fullPath, edge: .top)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(display.fullPath)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

private struct CommandBarAttemptRefusedNote: View {
    let text: String
    var symbol: String = "exclamationmark.circle.fill"

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .foregroundStyle(SettingsTheme.ink)
                .padding(.top, 1.5)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(SettingsTheme.ink)
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Apple Speech Consent (R6)

/// Explicit consent card shown on `.confirming` (classic and hybrid bar) before audio may leave this Mac
/// via Apple Speech Recognition. Captures the rendered `requestID` directly, has no default Return or text
/// field, never calls `onConfirm()`, and never starts the microphone on approval.
private struct CommandBarAppleSpeechConsentCard: View {
    let requestID: UUID
    let attemptRefused: Bool
    var voiceRefusal: String? = nil
    let showsStop: Bool
    let onStop: () -> Void
    let onMinimize: () -> Void
    let onAnswer: (UUID, AppleSpeechChoice) -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    private var attributedBody: AttributedString {
        let full = l10n.tr("speech.consent.body")
        var result = AttributedString(full)
        result.font = .system(size: 12.5, weight: .regular)
        result.foregroundColor = SettingsTheme.inkSecondary
        let recipient = l10n.tr("speech.consent.recipient_name")
        if let range = result.range(of: recipient) {
            result[range].font = .system(size: 12.5, weight: .medium)
            result[range].foregroundColor = SettingsTheme.ink
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(Color.uiNotice)
                    .frame(width: CommandPanelView.glyphWidth)
                    .padding(.top, 2)
                    .padding(.leading, ConsentCardMetrics.inset)
                    .padding(.trailing, CommandPanelView.glyphGap)
                    .accessibilityHidden(true)
                Text(l10n.tr("speech.consent.title"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    if showsStop {
                        CommandBarQuietStopButton(action: onStop)
                    }
                    CommandBarQuietMinimizeButton(action: onMinimize)
                }
                .fixedSize()
                .padding(.leading, 8)
            }
            .padding(.trailing, ConsentCardMetrics.inset)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "mic.slash.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .accessibilityHidden(true)
                    Text(l10n.tr("speech.consent.mic_off"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                }
                .accessibilityElement(children: .combine)
                .padding(.top, ConsentCardMetrics.titleToFirstGroup)

                Text(attributedBody)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, ConsentCardMetrics.rowGap)

                ZStack(alignment: .leading) {
                    // Invisible ghosts of both states reserve the taller height from the start.
                    instructionText
                        .opacity(0)
                        .accessibilityHidden(true)
                    CommandBarAttemptRefusedNote(text: l10n.tr("speech.consent.attempt_refused"))
                        .opacity(0)
                        .accessibilityHidden(true)
                    if let voiceRefusal {
                        CommandBarAttemptRefusedNote(text: voiceRefusal, symbol: "mic.fill")
                    } else if attemptRefused {
                        CommandBarAttemptRefusedNote(text: l10n.tr("speech.consent.attempt_refused"))
                    } else {
                        instructionText
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, ConsentCardMetrics.groupGap)
            }
            .padding(.leading, ConsentCardMetrics.textLeading)
            .padding(.trailing, ConsentCardMetrics.inset)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: CommandPanelView.controlGap) {
                    Spacer(minLength: 0)
                    localOnlyButton.fixedSize()
                    typeButton.fixedSize()
                    allowButton.fixedSize()
                }
                VStack(alignment: .trailing, spacing: CommandPanelView.controlGap) {
                    HStack(spacing: CommandPanelView.controlGap) {
                        Spacer(minLength: 0)
                        localOnlyButton.fixedSize()
                        typeButton.fixedSize()
                    }
                    HStack(spacing: CommandPanelView.controlGap) {
                        Spacer(minLength: 0)
                        allowButton.fixedSize()
                    }
                }
                VStack(alignment: .trailing, spacing: CommandPanelView.controlGap) {
                    HStack(spacing: 0) { Spacer(minLength: 0); localOnlyButton.fixedSize() }
                    HStack(spacing: 0) { Spacer(minLength: 0); typeButton.fixedSize() }
                    HStack(spacing: 0) { Spacer(minLength: 0); allowButton.fixedSize() }
                }
            }
            .padding(.top, ConsentCardMetrics.scopeToButtonsGap)
            .padding(.leading, ConsentCardMetrics.inset)
            .padding(.trailing, ConsentCardMetrics.inset)
        }
        .padding(.top, ConsentCardMetrics.inset)
        .padding(.bottom, ConsentCardMetrics.inset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("speech.consent.title"))
        .onChange(of: attemptRefused) { _, refused in
            if refused {
                AccessibilityNotification.Announcement(l10n.tr("speech.consent.attempt_refused")).post()
            }
        }
    }

    private var instructionText: some View {
        Text(l10n.tr("speech.consent.instruction"))
            .font(.system(size: 11.5))
            .foregroundStyle(SettingsTheme.inkSecondary)
            .lineSpacing(1.5)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var localOnlyButton: some View {
        CommandBarTextButton(title: l10n.tr("speech.consent.action.local_only"), prominent: false) {
            onAnswer(requestID, .localOnly)
        }
        .accessibilityHint(l10n.tr("speech.consent.action.local_only_hint"))
    }

    private var typeButton: some View {
        CommandBarTextButton(title: l10n.tr("speech.consent.action.type"), prominent: false) {
            onAnswer(requestID, .type)
        }
        .accessibilityHint(l10n.tr("speech.consent.action.type_hint"))
    }

    private var allowButton: some View {
        CommandBarTextButton(title: l10n.tr("speech.consent.action.allow"), prominent: true) {
            onAnswer(requestID, .allow)
        }
        .accessibilityHint(l10n.tr("speech.consent.action.allow_hint"))
    }
}

// MARK: - Standby First-Enable Consent Card (C1)

/// First-enable disclosure card shown in the bar before opening standby's continuous microphone.
/// Follows `CommandBarAppleSpeechConsentCard` and `ConsentCardMetrics`: no text field, Return never
/// approves, microphone stays closed until "Turn on" is deliberately clicked or Space-pressed.
private struct CommandBarStandbyConsentCard: View {
    let card: StandbyConsentCard
    let showsEscapeKey: Bool
    let showsStop: Bool
    let onStop: () -> Void
    let onMinimize: () -> Void
    let onAnswer: (UUID, StandbyConsentChoice) -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    private static let disclosures: [(symbol: String, key: String)] = [
        ("mic.fill", "standby.card.microphone"),
        ("ear", "standby.card.phrase"),
        ("trash", "standby.card.discards"),
        ("person.2", "standby.card.any_voice"),
        ("sparkles", "standby.card.goes_to_ai"),
    ]

    private var needsModelDownload: Bool {
        if case .notDownloaded = card.modelStatus { return true }
        return false
    }

    private var failedMessage: String? {
        guard case .failed(let message) = card.modelStatus else { return nil }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? l10n.tr("standby.card.download_failed") : trimmed
    }

    private var isModelBusy: Bool {
        switch card.modelStatus {
        case .downloading, .preparing: return true
        default: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(Color.uiNotice)
                    .frame(width: CommandPanelView.glyphWidth)
                    .padding(.top, 2)
                    .padding(.leading, ConsentCardMetrics.inset)
                    .padding(.trailing, CommandPanelView.glyphGap)
                    .accessibilityHidden(true)
                Text(l10n.tr("standby.card.title"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    if showsStop {
                        CommandBarQuietStopButton(action: onStop)
                    }
                    CommandBarQuietMinimizeButton(action: onMinimize)
                }
                .fixedSize()
                .padding(.leading, 8)
            }
            .padding(.trailing, ConsentCardMetrics.inset)

            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: ConsentCardMetrics.rowGap) {
                    ForEach(Self.disclosures, id: \.key) { row in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: row.symbol)
                                .font(.system(size: 13))
                                .foregroundStyle(SettingsTheme.inkSecondary)
                                .frame(width: 16, alignment: .center)
                                .padding(.top, 1.5)
                                .accessibilityHidden(true)
                            Text(l10n.tr(row.key))
                                .font(.system(size: 12.5))
                                .foregroundStyle(SettingsTheme.inkSecondary)
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.top, ConsentCardMetrics.titleToFirstGroup)

                if let languageName = card.unsupportedLanguageName {
                    Text(l10n.format("standby.card.language", languageName))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(SettingsTheme.ink)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, ConsentCardMetrics.groupGap)
                } else if let errorMessage = failedMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.uiNotice)
                            .frame(width: 16, alignment: .center)
                            .padding(.top, 1.5)
                            .accessibilityHidden(true)
                        Text(errorMessage)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(SettingsTheme.ink)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, ConsentCardMetrics.groupGap)
                } else if needsModelDownload {
                    Text(l10n.tr("standby.card.needs_model"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(SettingsTheme.ink)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, ConsentCardMetrics.groupGap)
                } else if case .downloading(let fraction) = card.modelStatus {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(l10n.format("voice.model.detail.downloading", String(Int(fraction * 100))))
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsTheme.ink)
                            .monospacedDigit()
                    }
                    .padding(.top, ConsentCardMetrics.groupGap)
                } else if card.modelStatus == .preparing {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(l10n.tr("voice.model.detail.preparing"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsTheme.ink)
                    }
                    .padding(.top, ConsentCardMetrics.groupGap)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.tr("standby.card.until_quit"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)

                    ZStack(alignment: .leading) {
                        instructionText.opacity(0).accessibilityHidden(true)
                        CommandBarAttemptRefusedNote(text: l10n.tr("speech.consent.attempt_refused"))
                            .opacity(0).accessibilityHidden(true)
                        if let voiceRefusal = card.voiceRefusal {
                            CommandBarAttemptRefusedNote(text: voiceRefusal, symbol: "mic.fill")
                        } else if card.attemptRefused {
                            CommandBarAttemptRefusedNote(text: l10n.tr("speech.consent.attempt_refused"))
                        } else {
                            instructionText
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, ConsentCardMetrics.groupGap)
            }
            .padding(.leading, ConsentCardMetrics.textLeading)
            .padding(.trailing, ConsentCardMetrics.inset)

            HStack(spacing: CommandPanelView.controlGap) {
                Spacer(minLength: 0)
                CommandBarTextButton(
                    title: l10n.tr("standby.card.not_now"),
                    prominent: false,
                    key: "esc",
                    showsKey: showsEscapeKey
                ) {
                    onAnswer(card.id, .notNow)
                }
                .fixedSize()

                if card.unsupportedLanguageName == nil, !isModelBusy {
                    if failedMessage != nil {
                        CommandBarTextButton(
                            title: l10n.tr("standby.card.retry"),
                            prominent: true
                        ) {
                            onAnswer(card.id, .downloadModel)
                        }
                        .fixedSize()
                    } else if needsModelDownload {
                        CommandBarTextButton(
                            title: l10n.format("standby.card.download", card.downloadSize),
                            prominent: true
                        ) {
                            onAnswer(card.id, .downloadModel)
                        }
                        .fixedSize()
                    } else {
                        CommandBarTextButton(
                            title: l10n.tr("standby.card.turn_on"),
                            prominent: true
                        ) {
                            onAnswer(card.id, .turnOn)
                        }
                        .accessibilityHint(l10n.tr("standby.card.turn_on_hint"))
                        .fixedSize()
                    }
                }
            }
            .padding(.top, ConsentCardMetrics.scopeToButtonsGap)
            .padding(.leading, ConsentCardMetrics.inset)
            .padding(.trailing, ConsentCardMetrics.inset)
        }
        .padding(.top, ConsentCardMetrics.inset)
        .padding(.bottom, ConsentCardMetrics.inset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("standby.card.title"))
        .onChange(of: card.attemptRefused) { _, refused in
            if refused {
                AccessibilityNotification.Announcement(l10n.tr("speech.consent.attempt_refused")).post()
            }
        }
    }

    private var instructionText: some View {
        Text(l10n.tr("speech.consent.instruction"))
            .font(.system(size: 11.5))
            .foregroundStyle(SettingsTheme.inkSecondary)
            .lineSpacing(1.5)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Plan-limit handover card (Preview 10)

/// Handover card modeled on `CommandBarAppleSpeechConsentCard`: no text field, Return never approves,
/// double 0.4 s deliberate-input guard enforced by `CommandPanelController`, and fixed 55 pt status slot
/// so readiness transitions never shift the layout.
private struct CommandBarHandoverCard: View {
    let requestID: UUID
    let offer: HandoverOffer
    let shownAt: Date
    let notice: HandoverCardNotice
    let countdownBucket: Int
    let showsEscapeKey: Bool
    let focus: HandoverButton?
    let privateInCapture: Bool
    let maxCardHeight: CGFloat
    let onMinimize: () -> Void
    let onAnswer: (UUID, HandoverChoice) -> Void
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var headerHeight: CGFloat = 0
    @State private var lowerHeight: CGFloat = 0
    @AccessibilityFocusState private var spokenFocus: HandoverButton?

    private var primaryName: String { offer.limitedProvider == .claude ? "Claude" : "Codex" }
    private var successorName: String { offer.successor.providerName }
    private var isReady: Bool { offer.readiness == .ready }
    private var language: ResolvedInterfaceLanguage { l10n.language }

    private var titleText: String {
        if offer.resetDateIsTrusted {
            let when = HandoverLimitFormatting.whenClause(for: offer.resetsAt, now: shownAt, language: language)
            return l10n.format("limit.card.title", primaryName, when, successorName, offer.successor.modelDisplayName)
        }
        return l10n.format("limit.card.title_no_date", primaryName, successorName, offer.successor.modelDisplayName)
    }

    private var untilLabel: String {
        HandoverLimitFormatting.untilFragment(
            for: offer.resetsAt,
            now: shownAt,
            resetDateIsTrusted: offer.resetDateIsTrusted,
            language: language
        )
    }

    private var useUntilTitle: String {
        l10n.format("limit.card.use_until", successorName, untilLabel)
    }

    private var attributedBody: AttributedString {
        let full = l10n.format("limit.card.body", successorName)
        var result = AttributedString(full)
        result.font = .system(size: 12.5, weight: .regular)
        result.foregroundColor = SettingsTheme.inkSecondary
        if let range = result.range(of: successorName) {
            result[range].font = .system(size: 12.5, weight: .medium)
            result[range].foregroundColor = SettingsTheme.ink
        }
        return result
    }

    private var addressValue: String? {
        if offer.successor.isLoopback { return l10n.tr("limit.this_mac") }
        return offer.successor.destinationAddress
    }

    private var countdownText: String {
        if countdownBucket == 0 {
            return l10n.tr("limit.card.countdown_last")
        }
        return l10n.format("limit.card.countdown", String(countdownBucket))
    }

    private var scrollMaxHeight: CGFloat {
        guard maxCardHeight.isFinite else { return .infinity }
        let header = headerHeight > 0 ? headerHeight : 44
        let lower = lowerHeight > 0 ? lowerHeight : 196
        let chrome = ConsentCardMetrics.inset * 2 + header + lower + ConsentCardMetrics.titleToFirstGroup
        return max(44, maxCardHeight - chrome)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
                .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { headerHeight = $0 }

            CommandBarConfirmScroll(maxHeight: scrollMaxHeight) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(attributedBody)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let addressValue {
                        HStack(alignment: .firstTextBaseline, spacing: ConsentCardMetrics.columnGap) {
                            Text(l10n.tr("limit.card.address"))
                                .font(.system(size: 12.5))
                                .foregroundStyle(SettingsTheme.inkSecondary)
                            Text(verbatim: addressValue)
                                .font(.system(size: 12.5,
                                              weight: .regular,
                                              design: offer.successor.isLoopback ? .default : .monospaced))
                                .foregroundStyle(SettingsTheme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.top, ConsentCardMetrics.rowGap)
                    }

                    if !offer.resetDateIsTrusted {
                        Text(l10n.format("limit.card.no_date_note", primaryName, untilLabel, primaryName))
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, ConsentCardMetrics.rowGap)
                    }
                }
            }
            .padding(.top, ConsentCardMetrics.titleToFirstGroup)
            .padding(.leading, ConsentCardMetrics.textLeading)
            .padding(.trailing, ConsentCardMetrics.inset)

            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    readinessBlock
                        .padding(.top, ConsentCardMetrics.groupGap)

                    noticeSlot
                        .padding(.top, ConsentCardMetrics.groupGap)

                    Text(countdownText)
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .padding(.top, 2)
                }
                .padding(.leading, ConsentCardMetrics.textLeading)
                .padding(.trailing, ConsentCardMetrics.inset)

                buttonRow
                    .padding(.top, ConsentCardMetrics.scopeToButtonsGap)
                    .padding(.leading, ConsentCardMetrics.inset)
                    .padding(.trailing, ConsentCardMetrics.inset)
            }
            .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { lowerHeight = $0 }
        }
        .padding(.top, ConsentCardMetrics.inset)
        .padding(.bottom, ConsentCardMetrics.inset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(titleText)
        .onAppear {
            AccessibilityNotification.Announcement("\(titleText) \(l10n.format("limit.card.body", successorName))").post()
        }
        .onChange(of: focus) { _, button in
            if let button { spokenFocus = button }
        }
        .onChange(of: offer.readiness) { oldState, newState in
            guard oldState != newState else { return }
            switch newState {
            case .ready:
                AccessibilityNotification.Announcement(l10n.format("limit.card.ready", successorName)).post()
            case let .failed(reason):
                AccessibilityNotification.Announcement("\(l10n.format("limit.card.not_ready", successorName)) \(reason)").post()
            case .checking:
                break
            }
        }
        .onChange(of: notice) { oldNotice, newNotice in
            guard oldNotice != newNotice else { return }
            switch newNotice {
            case .chooseOnCard:
                AccessibilityNotification.Announcement(l10n.tr("limit.card.choose_on_card")).post()
            case .attemptRefused:
                AccessibilityNotification.Announcement(l10n.tr("limit.card.attempt_refused")).post()
            case .approveByClick:
                AccessibilityNotification.Announcement(l10n.tr("standby.approve_by_click")).post()
            case .none:
                break
            }
        }
        .onChange(of: countdownBucket) { oldBucket, newBucket in
            if oldBucket != 0 && newBucket == 0 {
                AccessibilityNotification.Announcement(l10n.tr("limit.card.countdown_last")).post()
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .top, spacing: 0) {
            Image(systemName: "questionmark.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(Color.uiNotice)
                .frame(width: CommandPanelView.glyphWidth)
                .padding(.top, 2)
                .padding(.leading, ConsentCardMetrics.inset)
                .padding(.trailing, CommandPanelView.glyphGap)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: ConsentCardMetrics.titleToBadgeGap) {
                Text(verbatim: titleText)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                if privateInCapture {
                    HStack(spacing: 5) {
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 11))
                            .accessibilityHidden(true)
                        Text(l10n.tr("bar.confirm.private_badge"))
                            .font(.system(size: 11.5))
                    }
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .accessibilityElement(children: .combine)
                }
            }
            CommandBarQuietMinimizeButton(action: onMinimize)
                .padding(.leading, 8)
        }
        .padding(.trailing, ConsentCardMetrics.inset)
    }

    /// Fixed 55 pt minimum height so switching between checking and ready never shifts the card.
    private var readinessBlock: some View {
        VStack(alignment: .leading, spacing: ConsentCardMetrics.rowGap) {
            switch offer.readiness {
            case .checking:
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                        .frame(width: 14, height: 14)
                        .accessibilityHidden(true)
                    Text(l10n.format("limit.card.checking", successorName))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(SettingsTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                scopeText
            case .ready:
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(SettingsTheme.ink)
                        .accessibilityHidden(true)
                    Text(l10n.format("limit.card.ready", successorName))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(SettingsTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                scopeText
            case let .failed(reason):
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(SettingsTheme.ink)
                            .accessibilityHidden(true)
                        Text(l10n.format("limit.card.not_ready", successorName))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(SettingsTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(verbatim: reason)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 19)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 55, alignment: .topLeading)
    }

    private var scopeText: some View {
        Text(l10n.format("limit.card.scope", useUntilTitle))
            .font(.system(size: 11.5))
            .foregroundStyle(SettingsTheme.inkSecondary)
            .lineSpacing(1.5)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var noticeSlot: some View {
        ZStack(alignment: .leading) {
            instructionText.opacity(0).accessibilityHidden(true)
            CommandBarAttemptRefusedNote(text: l10n.tr("limit.card.choose_on_card"))
                .opacity(0).accessibilityHidden(true)
            CommandBarAttemptRefusedNote(text: l10n.tr("limit.card.attempt_refused"))
                .opacity(0).accessibilityHidden(true)
            CommandBarAttemptRefusedNote(text: l10n.tr("standby.approve_by_click"), symbol: "mic.fill")
                .opacity(0).accessibilityHidden(true)
            switch notice {
            case .none:
                instructionText
            case .chooseOnCard:
                CommandBarAttemptRefusedNote(text: l10n.tr("limit.card.choose_on_card"))
            case .attemptRefused:
                CommandBarAttemptRefusedNote(text: l10n.tr("limit.card.attempt_refused"))
            case .approveByClick:
                CommandBarAttemptRefusedNote(text: l10n.tr("standby.approve_by_click"), symbol: "mic.fill")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var instructionText: some View {
        Text(l10n.tr("speech.consent.instruction"))
            .font(.system(size: 11.5))
            .foregroundStyle(SettingsTheme.inkSecondary)
            .lineSpacing(1.5)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var buttonRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: CommandPanelView.controlGap) {
                Spacer(minLength: 0)
                stopButton.fixedSize()
                useUntilButton.fixedSize()
                finishButton.fixedSize()
            }
            VStack(alignment: .trailing, spacing: CommandPanelView.controlGap) {
                HStack(spacing: CommandPanelView.controlGap) {
                    Spacer(minLength: 0)
                    stopButton.fixedSize()
                    useUntilButton.fixedSize()
                }
                HStack(spacing: CommandPanelView.controlGap) {
                    Spacer(minLength: 0)
                    finishButton.fixedSize()
                }
            }
            VStack(alignment: .trailing, spacing: CommandPanelView.controlGap) {
                HStack(spacing: 0) { Spacer(minLength: 0); stopButton.fixedSize() }
                HStack(spacing: 0) { Spacer(minLength: 0); useUntilButton.fixedSize() }
                HStack(spacing: 0) { Spacer(minLength: 0); finishButton.fixedSize() }
            }
        }
    }

    @ViewBuilder
    private func focusRing(_ button: HandoverButton) -> some View {
        if focus == button {
            RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                .strokeBorder(Color.uiAccent, lineWidth: 2)
                .padding(-4)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var stopButton: some View {
        CommandBarTextButton(title: l10n.tr("limit.card.stop"), prominent: false,
                             key: "esc", showsKey: showsEscapeKey) {
            onAnswer(requestID, .stop)
        }
        .accessibilityLabel(l10n.tr("limit.card.stop"))
        .accessibilityHint(l10n.format("limit.card.stop_hint", successorName))
        .accessibilityFocused($spokenFocus, equals: .stop)
        .overlay(focusRing(.stop))
    }

    private var useUntilButton: some View {
        CommandBarTextButton(title: useUntilTitle, prominent: false) {
            onAnswer(requestID, .untilReset)
        }
        .disabled(!isReady)
        .accessibilityLabel(useUntilTitle)
        .accessibilityHint(l10n.tr("limit.card.use_until_hint"))
        .accessibilityFocused($spokenFocus, equals: .untilReset)
        .overlay(focusRing(.untilReset))
    }

    private var finishButton: some View {
        CommandBarTextButton(title: l10n.tr("limit.card.finish"), prominent: true) {
            onAnswer(requestID, .thisTaskOnly)
        }
        .disabled(!isReady)
        .accessibilityLabel(l10n.tr("limit.card.finish"))
        .accessibilityHint(l10n.tr("limit.card.finish_hint"))
        .accessibilityFocused($spokenFocus, equals: .thisTask)
        .overlay(focusRing(.thisTask))
    }
}

/// A scroll area that grows with its content up to `maxHeight`, fades edges with more to read, and
/// optionally stays pinned to the newest item.
struct CommandBarFadingScroll<Content: View>: View {
    struct Edges: Equatable {
        var top = false
        var bottom = false
    }

    let maxHeight: CGFloat
    let fade: CGFloat
    let pinnedID: UUID?
    @ViewBuilder let content: () -> Content
    @State private var contentHeight: CGFloat = 0
    @State private var edges = Edges()
    private let space = "commandBarScroll"

    static func edges(offset: CGFloat, contentHeight: CGFloat, maxHeight: CGFloat) -> Edges {
        guard contentHeight > maxHeight else { return Edges() }
        return Edges(top: offset < -0.5, bottom: contentHeight + offset > maxHeight + 0.5)
    }

    var body: some View {
        let height = min(max(contentHeight, 1), maxHeight)
        let overflows = edges.top || edges.bottom
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Measured directly: a preference key from inside the scroll view never arrived in this panel,
                    // which left the conversation 1 pt tall (messages, errors included, cut off to a sliver).
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
                    // Store only edge booleans so scrolling inside the middle rebuilds nothing.
                    .onGeometryChange(for: Edges.self, of: { proxy in
                        Self.edges(offset: proxy.frame(in: .named(space)).minY,
                                   contentHeight: proxy.size.height,
                                   maxHeight: proxy.bounds(of: .named(space))?.height ?? maxHeight)
                    }) { edges = $0 }
            }
            .coordinateSpace(name: space)
            .scrollIndicators(overflows ? .automatic : .never)
            .scrollDisabled(!overflows)
            // The stack gives history what remains after every other row, including remote access.
            .frame(minHeight: 1, idealHeight: height, maxHeight: height)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { _ in scrollToPinned(proxy) }
            .mask {
                VStack(spacing: 0) {
                    if edges.top {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: fade)
                    }
                    Color.black
                    if edges.bottom {
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: fade)
                    }
                }
            }
            .onAppear { scrollToPinned(proxy) }
            .onChange(of: pinnedID) { scrollToPinned(proxy) }
            .onChange(of: contentHeight) { scrollToPinned(proxy) }
        }
    }

    private func scrollToPinned(_ proxy: ScrollViewProxy) {
        guard let pinnedID else { return }
        proxy.scrollTo(pinnedID, anchor: .bottom)
    }
}

// MARK: - Animation lifecycle

private struct CommandBarAnimatesKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// False while the bar is off screen: looping animations pause instead of redrawing a hidden window.
    var commandBarAnimates: Bool {
        get { self[CommandBarAnimatesKey.self] }
        set { self[CommandBarAnimatesKey.self] = newValue }
    }
}

// MARK: - AppKit bridges

/// Empty space that drags the bar. A click that doesn't move it (3 pt or less) focuses the field instead.
struct CommandPanelDragArea: NSViewRepresentable {
    var onClick: () -> Void = {}
    var onDragStarted: () -> Void = {}
    var onDragEnded: () -> Void = {}

    func makeNSView(context: Context) -> CommandPanelDragView {
        let view = CommandPanelDragView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: CommandPanelDragView, context: Context) {
        view.onClick = onClick
        view.onDragStarted = onDragStarted
        view.onDragEnded = onDragEnded
    }
}

final class CommandPanelDragView: NSView {
    static let clickThreshold: CGFloat = 3
    var onClick: (() -> Void)?
    /// Before the drag loop starts (the controller holds layout until the button is released).
    var onDragStarted: (() -> Void)?
    var onDragEnded: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let origin = window.frame.origin
        onDragStarted?()
        // Synchronous: returns once the button is released.
        window.performDrag(with: event)
        let moved = hypot(window.frame.origin.x - origin.x, window.frame.origin.y - origin.y)
        if moved > Self.clickThreshold { onDragEnded?() } else { onClick?() }
    }
}

/// A borderless single-line NSTextField. Return/Escape go through the field editor's
/// command handling, so input-method composition keeps working.
struct CommandPanelTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var fontSize: CGFloat = 15
    let onReturn: () -> Void
    let onEscape: () -> Void
    var onMoveUp: () -> Bool = { false }
    var onMoveDown: () -> Bool = { false }
    var onTab: () -> Bool = { false }
    var onEdit: () -> Void = {}
    let onCreate: (NSTextField) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: fontSize, weight: .regular)
        field.textColor = .labelColor
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.lineBreakMode = .byClipping
        field.setAccessibilityLabel(L10n.tr("bar.textfield.a11y"))
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        applyPlaceholder(to: field, coordinator: context.coordinator)
        onCreate(field)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        // Reading `stringValue` ends an input method's composition, so a field being composed in is left alone.
        let isComposing = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
        if !isComposing, field.stringValue != text { field.stringValue = text }
        field.setAccessibilityLabel(L10n.tr("bar.textfield.a11y"))
        applyPlaceholder(to: field, coordinator: context.coordinator)
    }

    private func applyPlaceholder(to field: NSTextField, coordinator: Coordinator) {
        guard coordinator.placeholder != placeholder else { return }
        coordinator.placeholder = placeholder
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: NSColor.placeholderTextColor,
        ])
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: CommandPanelTextField
        var placeholder: String?

        init(parent: CommandPanelTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
            parent.onEdit()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onReturn()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape()
                return true
            case #selector(NSResponder.moveUp(_:)):
                return parent.onMoveUp()
            case #selector(NSResponder.moveDown(_:)):
                return parent.onMoveDown()
            case #selector(NSResponder.insertTab(_:)):
                return parent.onTab()
            default:
                return false
            }
        }
    }
}

// MARK: - Skill Start Card (§8) & Local Slash List (Preview 11, ticket 14)

/// Local `/` filtered list of verified skills. Always hidden from external capture (`sharingType = .none`).
/// Uses zero `.help()` / `toolTip` so macOS never spawns a separate tooltip window.
private struct CommandBarSkillSlashList: View {
    let state: SkillSlashListState
    let onSelect: (SkillSlashCandidate) -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(SettingsTheme.hairline)
                .frame(height: 1)
                .padding(.horizontal, CommandPanelView.leadingPadding)
                .accessibilityHidden(true)

            if let notice = state.notice {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.uiNotice)
                        .accessibilityHidden(true)
                    Text(notice)
                        .font(.system(size: 12.5))
                        .foregroundStyle(SettingsTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, CommandPanelView.leadingPadding)
                .padding(.vertical, 10)
            } else if state.items.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .accessibilityHidden(true)
                    Text(l10n.tr("skills.slash.empty"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                }
                .padding(.horizontal, CommandPanelView.leadingPadding)
                .padding(.vertical, 10)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(state.items.enumerated()), id: \.element.id) { index, item in
                                let isSelected = state.selectedIndex == index
                                Button {
                                    onSelect(item)
                                } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        Text("/\(item.name)")
                                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(SettingsTheme.ink)
                                            .lineLimit(1)
                                        Text(item.description)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(SettingsTheme.inkSecondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Text("v\(item.revision)")
                                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                                            .foregroundStyle(SettingsTheme.inkSecondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(isSelected ? SettingsTheme.rowActive : .clear)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(isSelected ? Color.uiAccent : .clear, lineWidth: 1)
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .id(item.id)
                                .buttonStyle(.plain)
                                .accessibilityLabel("/\(item.name), \(item.description), v\(item.revision)")
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    }
                    .frame(maxHeight: 220)
                    .onChange(of: state.selectedIndex) { _, newValue in
                        guard let newValue, state.items.indices.contains(newValue) else { return }
                        withAnimation(nil) {
                            proxy.scrollTo(state.items[newValue].id, anchor: nil)
                        }
                    }
                }
            }

            Rectangle()
                .fill(SettingsTheme.hairline)
                .frame(height: 1)
                .padding(.horizontal, CommandPanelView.leadingPadding)
                .accessibilityHidden(true)

            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Image(systemName: "eye.slash.fill")
                        .font(.system(size: 10))
                        .accessibilityHidden(true)
                    Text(l10n.tr("bar.confirm.private_badge"))
                }
                .foregroundStyle(SettingsTheme.inkSecondary)
                Spacer(minLength: 8)
                Text(l10n.tr("skills.slash.keys_hint"))
                    .foregroundStyle(SettingsTheme.inkSecondary)
            }
            .font(.system(size: 11))
            .padding(.horizontal, CommandPanelView.leadingPadding)
            .padding(.vertical, 7)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("skills.slash.a11y"))
    }
}

/// Public skill start consent card on the command bar (spec v6 §8).
/// Shows ONLY:
/// - fixed action name (`skills.start_card.title`)
/// - source type and material count (`SkillPublicSummary`)
/// - fixed one-time consent & privacy lines
/// Never displays skill names, descriptions, targets, arguments, accounts, secrets, or field values.
/// Hidden from external recordings by default; Return and voice never approve.
private struct CommandBarSkillStartCard: View {
    let card: SkillStartConsentCard
    let showsEscapeKey: Bool
    let showsStop: Bool
    let focus: SkillStartConsentButton?
    let onStop: () -> Void
    let onMinimize: () -> Void
    let onAnswer: (UUID, Bool) -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    private var title: String { l10n.tr(card.opensReview ? "skills.agent.card.title" : "skills.start_card.title") }
    private var startTitle: String { l10n.tr(card.opensReview ? "skills.agent.card.open" : "skills.run.start") }

    private var scopeAttributedText: AttributedString {
        let full = l10n.format(card.opensReview ? "skills.agent.card.scope" : "bar.confirm.scope_note", String(Int(CommandPanelController.confirmTimeout)))
        var result = AttributedString(full)
        result.font = .system(size: 11.5, weight: .regular)
        result.foregroundColor = SettingsTheme.inkSecondary
        let lead = l10n.tr("bar.confirm.one_time_badge") + "."
        if let range = result.range(of: lead) {
            result[range].font = .system(size: 11.5, weight: .medium)
            result[range].foregroundColor = SettingsTheme.ink
        }
        return result
    }

    private var refusalText: String {
        if let voice = card.voiceRefusal, !voice.isEmpty { return voice }
        return l10n.format("bar.confirm.attempt_refused_no_return", startTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(Color.uiNotice)
                    .frame(width: CommandPanelView.glyphWidth)
                    .padding(.top, 2)
                    .padding(.leading, ConsentCardMetrics.inset)
                    .padding(.trailing, CommandPanelView.glyphGap)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    if showsStop {
                        CommandBarQuietStopButton(action: onStop)
                    }
                    CommandBarQuietMinimizeButton(action: onMinimize)
                }
                .fixedSize()
                .padding(.leading, 8)
            }
            .padding(.trailing, ConsentCardMetrics.inset)

            VStack(alignment: .leading, spacing: 0) {
                if card.privateInCapture {
                    HStack(spacing: 6) {
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 11))
                            .accessibilityHidden(true)
                        Text(l10n.tr("bar.confirm.private_badge"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .padding(.top, ConsentCardMetrics.titleToBadgeGap)
                    .accessibilityElement(children: .combine)
                }

                // Strictly public metadata only (spec v6 §8): fixed source type + material count.
                Text(card.summary.text)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SettingsTheme.ink)
                    .monospacedDigit()
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, ConsentCardMetrics.titleToFirstGroup)

                Text(l10n.tr("skills.start_card.private_hint"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, ConsentCardMetrics.rowGap)

                Text(scopeAttributedText)
                    .lineSpacing(1.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, ConsentCardMetrics.contentToScopeGap)

                ZStack(alignment: .leading) {
                    // Always reserved so buttons never shift when an attempt is refused.
                    CommandBarAttemptRefusedNote(text: l10n.format("bar.confirm.attempt_refused_no_return", startTitle))
                        .opacity(0)
                        .accessibilityHidden(true)
                    if let voice = card.voiceRefusal, !voice.isEmpty {
                        CommandBarAttemptRefusedNote(text: voice)
                    } else if card.attemptRefused {
                        CommandBarAttemptRefusedNote(text: refusalText)
                    }
                }
                .padding(.top, ConsentCardMetrics.rowGap)

                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    CommandBarTextButton(
                        title: l10n.tr(card.opensReview ? "mcp.card.decline" : "bar.confirm.cancel"),
                        prominent: false,
                        key: showsEscapeKey ? "Esc" : nil,
                        action: { onAnswer(card.id, false) }
                    )
                    .overlay {
                        if focus == .cancel {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.9), lineWidth: 2)
                                .padding(-2)
                                .accessibilityHidden(true)
                        }
                    }
                    // No Return shortcut badge: Return never approves a skill start.
                    CommandBarTextButton(
                        title: startTitle,
                        prominent: true,
                        key: nil,
                        action: { onAnswer(card.id, true) }
                    )
                    .overlay {
                        if focus == .start {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.9), lineWidth: 2)
                                .padding(-2)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityHint(l10n.tr(card.opensReview ? "skills.agent.card.hint" : "bar.confirm.continue_hint_no_return"))
                }
                .padding(.top, ConsentCardMetrics.scopeToButtonsGap)
            }
            .padding(.leading, ConsentCardMetrics.textLeading)
            .padding(.trailing, ConsentCardMetrics.inset)
        }
        .padding(.top, ConsentCardMetrics.inset)
        .padding(.bottom, ConsentCardMetrics.inset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}
