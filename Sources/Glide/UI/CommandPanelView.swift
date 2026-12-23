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
    static let confirmMaxHeight: CGFloat = 240
    static let historyMaxHeight: CGFloat = 320
    static let maxHeightFraction: CGFloat = 0.6

    static func radius(for surface: CommandBarSurface) -> CGFloat {
        surface == .resting ? restingRadius : expandedRadius
    }

    static func minimumHeight(for surface: CommandBarSurface) -> CGFloat {
        surface == .resting ? restingSize.height : rowHeight
    }

    @ObservedObject var model: CommandPanelModel
    let meter: CommandPanelVoiceMeter
    let pointer: CommandBarPointer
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
            && model.clipStatus == nil
            && !(model.isListening && model.isPushToTalkSession)
        let showsSheetBelowChecking = !model.usesHybridCard && model.sheetIsVisible
            && model.surface != .typing
            && (model.surface != .finished || model.latestReply != nil)
        VStack(spacing: 0) {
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
                    .padding(.bottom, showsSheetBelowChecking ? CommandPanelView.sheetSpacing : CommandPanelView.sheetBottom)
                    .transition(.identity)
            }
            if model.usesHybridCard, model.checkingModelID == nil, let hint = model.setupHint,
               !model.phase.isBusy, !model.isListening, model.confirmation == nil,
               model.appleSpeechRequestID == nil, model.clipStatus == nil {
                CommandBarHint(text: hint, actionTitle: model.setupHintActionTitle,
                               actionHintKey: model.setupHintActionHintKey, onAction: model.onSetupHintAction)
                    .padding(.bottom, CommandPanelView.sheetBottom)
                    .transition(.identity)
            }
            if !model.usesHybridCard && model.sheetIsVisible {
                CommandBarSheet(model: model, meter: meter)
                    .transition(.identity)
            }
        }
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
        .fixedSize(horizontal: false, vertical: true)
        // The window follows this height (a preference key never reached the window here).
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
            model.onContentHeightChange(height)
        }
        .scaleEffect(model.presentScale, anchor: model.displayAnchor.unitPoint)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.9), value: surface)
        // minHeight 0: until the window has grown, overflow goes below instead of the content
        // being centered and cut off at the top.
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: model.displayAnchor.alignment)
        .coordinateSpace(name: CommandBarPointer.space)
        .environmentObject(pointer)
        .followsLook()
        .environment(\.colorScheme, .dark)
        .environment(\.commandBarAnimates, model.isOnScreen)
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
        case .working, .steering, .confirming, .finished: return .status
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
            .padding(.leading, CommandPanelView.leadingPadding)
            .padding(.trailing, CommandPanelView.glyphGap)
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
        .help(model.hotKeyName.isEmpty ? Brand.name : "\(Brand.name) (\(model.hotKeyName))")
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
                    .help(l10n.tr("bar.listening.esc_help"))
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
        case .error: return .error
        case .finished: return model.outcome == .stopped ? .stopped : .check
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
            } else if model.surface == .finished {
                HStack(spacing: 6) {
                    if let reply = model.latestReply {
                        CommandBarCopyReply(text: reply.text)
                    }
                    CommandBarSettingsButton(action: model.onSettings)
                    CommandBarMicButton(isListening: false, diameter: 26, meter: nil, action: model.onToggleVoice)
                }
            }
        }
        .help(model.surface == .working || model.surface == .steering
              ? (model.messages.last(where: { $0.role == .user && !$0.isSteer })?.text ?? "") : (model.latencyText ?? ""))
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
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        CommandBarRow(model: model, glyph: glyph, allowsMinimize: isFirst) {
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
    case none, ember, emberBreathing, ring, arc, hand, check, stopped, error, pause, info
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
        case .hand: return L10n.tr("bar.glyph.confirm")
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
                .help(l10n.tr("bar.clip.cancel_help"))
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
            .help(l10n.tr("bar.mic.help_base")
                  + (hotKeyName.isEmpty ? "" : l10n.format("bar.mic.help_ptt", hotKeyName)))
            .accessibilityLabel(l10n.tr("bar.mic.a11y"))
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
        .help(l10n.tr("bar.waveform.stop_help"))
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
        .help(l10n.tr("bar.stop.help"))
        .accessibilityLabel(l10n.tr("bar.stop.a11y"))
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
        .help(hotKeyName.isEmpty ? l10n.tr("bar.minimize.help") : l10n.format("bar.minimize.help_key", hotKeyName))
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
                    .foregroundStyle(.tertiary)
            } else if let startedAt {
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    Text(CommandBarTiming.elapsedText(context.date.timeIntervalSince(startedAt)))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .lineLimit(1)
        .fixedSize()
        .help(tooltip ?? "")
    }
}

/// Text buttons in sheets: 28 pt, secondary (neutral fill) or prominent (accent fill).
private struct CommandBarButtonStyle: ButtonStyle {
    let prominent: Bool
    var hovered = false
    @Environment(\.isEnabled) private var isEnabled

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
                    .fill(Color.white.opacity(isEnabled && prominent && hovered ? 0.08 : 0))
            )
            .opacity(!isEnabled ? 0.65 : (configuration.isPressed ? 0.75 : 1))
            .contentShape(Rectangle())
    }
}

private struct CommandBarTextButton: View {
    let title: String
    let prominent: Bool
    var key: String?
    let action: () -> Void

    var body: some View {
        CommandBarHoverReader { hovered in
            Button(action: action) {
                HStack(spacing: 6) {
                    Text(title)
                    if let key {
                        Text(key).font(.system(size: 11)).opacity(0.55)
                            .accessibilityHidden(true)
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
                    if model.checkingModelID == nil, let hint = model.setupHint {
                        CommandBarHint(text: hint, actionTitle: model.setupHintActionTitle,
                                       actionHintKey: model.setupHintActionHintKey, onAction: model.onSetupHintAction)
                            .transition(.identity)
                    }
                }
                .padding(.bottom, CommandPanelView.conversationBottom)
            } else {
                switch model.surface {
                case .typing:
                    if model.checkingModelID == nil, let hint = model.setupHint {
                        CommandBarHint(text: hint, actionTitle: model.setupHintActionTitle,
                                       actionHintKey: model.setupHintActionHintKey, onAction: model.onSetupHintAction)
                            .padding(.bottom, CommandPanelView.sheetBottom)
                            .transition(.identity)
                    }
                case .confirming:
                    if let requestID = model.appleSpeechRequestID {
                        CommandBarAppleSpeechConsentCard(
                            requestID: requestID,
                            attemptRefused: model.appleSpeechAttemptRefused,
                            onAnswer: model.onAppleSpeechAnswer
                        )
                        .id(requestID)
                        .transition(.identity)
                    } else if let question = model.confirmation {
                        let confirmationID = model.confirmationID ?? UUID()
                        VStack(spacing: 0) {
                            CommandBarConfirm(
                                confirmationID: confirmationID,
                                question: question,
                                showsEscapeKey: model.panelIsKey,
                                showsReturnKey: model.panelIsKey && model.input.isEmpty,
                                attemptRefused: model.confirmationAttemptRefused,
                                privateInCapture: model.confirmationPrivateInCapture,
                                maxCardHeight: model.maxCardHeight,
                                onAnswer: { id, approved in
                                    if model.confirmationID != nil {
                                        model.onConfirmAnswer(id, approved)
                                    } else {
                                        model.onConfirm(approved)
                                    }
                                }
                            )
                            .id(confirmationID)
                            if model.panelIsKey {
                                // Typed words answer the card as a steer (it declines, then sends them).
                                CommandBarFieldRow(model: model, meter: meter, glyph: .none,
                                                   placeholder: L10n.tr("bar.prompt.confirm_steer"),
                                                   isFirst: false)
                            }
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
                    if model.latestReply != nil || (model.surface == .finished && model.setupHint != nil && model.checkingModelID == nil) {
                        VStack(alignment: .leading, spacing: CommandPanelView.sheetSpacing) {
                            if let reply = model.latestReply {
                                CommandBarReply(message: reply, isClip: model.outcome == .described,
                                                isStreaming: model.isWritingReply)
                            }
                            if model.surface == .finished, model.checkingModelID == nil, let hint = model.setupHint {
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
        .help(l10n.tr("bar.copy_reply.help"))
        .accessibilityLabel(l10n.tr(copied ? "bar.copy_reply.copied" : "bar.copy_reply.help"))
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
                        CommandBarHistoryItem(
                            message: message,
                            isStreaming: message.id == streamingID,
                            l10nRevision: l10n.revision,
                            actions: message.id == newestErrorID
                                ? CommandBarErrorActions(retryInstruction: model.retryInstruction,
                                                         retryEnabled: model.checkingModelID == nil,
                                                         onRetry: { model.onRetry() }, onSettings: { model.onSettings() })
                                : nil)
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

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                switch message.role {
                case .user: Text(L10n.tr(message.isSteer ? "bar.message.you_steer" : "bar.message.you")).foregroundStyle(.secondary)
                case .agent: Text("Hyperglide").foregroundStyle(Color.uiAccent)
                case .error: Text(L10n.tr("bar.message.error")).foregroundStyle(Color.red)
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
                    CommandBarErrorButtons(actions: actions)
                        .padding(.top, CommandPanelView.sheetSpacing)
                }
            }
        }
        .padding(.horizontal, CommandPanelView.sheetTextTrailing)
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
        }
    }
}

private struct CommandBarErrorButtons: View {
    let actions: CommandBarErrorActions
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let settingsTitle = actions.settingsTitle ?? l10n.tr("bar.error.settings")
        HStack(spacing: CommandPanelView.controlGap) {
            Spacer(minLength: 0)
            CommandBarTextButton(title: settingsTitle, prominent: false) { actions.onSettings() }
                .accessibilityLabel(settingsTitle)
                .accessibilityHint(actions.settingsHintKey.map { l10n.tr($0) } ?? "")
            if let instruction = actions.retryInstruction {
                CommandBarTextButton(title: l10n.tr("bar.error.try_again"), prominent: true) { actions.onRetry() }
                    .disabled(!actions.retryEnabled)
                    .help(l10n.format("bar.error.try_again_help", instruction.truncatedForDisplay(60)))
            }
        }
        .padding(.trailing, CommandPanelView.buttonRowTrailing)
    }
}

/// The error message in primary text (only the glyph is red), then Settings… (or the matching repair) and Try Again.
private struct CommandBarErrorBody: View {
    @ObservedObject var model: CommandPanelModel
    let message: CommandPanelModel.Message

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
            CommandBarErrorButtons(actions: CommandBarErrorActions(
                retryInstruction: model.retryInstruction,
                retryEnabled: model.checkingModelID == nil,
                settingsTitle: repair?.title,
                settingsHintKey: repair?.hintKey,
                onRetry: { model.onRetry() },
                onSettings: repair?.action ?? { model.onSettings() }
            ))
            .padding(.top, 14)
        }
        .padding(.bottom, CommandPanelView.sheetBottom)
    }
}

private struct CommandBarConfirm: View {
    let confirmationID: UUID
    let question: String
    /// Escape declines while the panel has keyboard focus.
    let showsEscapeKey: Bool
    /// Return approves only while the panel has keyboard focus and the steer field is empty.
    let showsReturnKey: Bool
    let attemptRefused: Bool
    let privateInCapture: Bool
    let maxCardHeight: CGFloat
    let onAnswer: (UUID, Bool) -> Void
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var questionHeight: CGFloat = 0

    private var questionMaxHeight: CGFloat {
        let chrome: CGFloat = 200
            + (showsEscapeKey ? CommandPanelView.rowHeight : 0)
            + (attemptRefused ? 48 : 0)
        let available = maxCardHeight.isFinite
            ? max(88, maxCardHeight - chrome)
            : CommandPanelView.confirmMaxHeight
        return min(available, CommandPanelView.confirmMaxHeight)
    }

    var body: some View {
        let questionOverflows = questionHeight > questionMaxHeight
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                if privateInCapture {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            oneTimeBadge.fixedSize()
                            privateBadge.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            oneTimeBadge.fixedSize()
                            privateBadge.fixedSize()
                        }
                    }
                } else {
                    oneTimeBadge.fixedSize()
                }

                ScrollView(.vertical) {
                    Text(verbatim: question)
                        .font(.system(size: 14.5))
                        .foregroundStyle(.primary)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 9)
                        .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { height in
                            questionHeight = height
                        }
                }
                .scrollIndicators(questionOverflows ? .automatic : .never)
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(questionHeight, 1), questionMaxHeight))
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.75)
                )

                Text(l10n.format("bar.confirm.scope_note", String(Int(CommandPanelController.confirmTimeout))))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CommandPanelView.textColumnX)
            .padding(.trailing, CommandPanelView.sheetTextTrailing)

            if attemptRefused {
                CommandBarAttemptRefusedNote(text: l10n.tr("bar.confirm.attempt_refused"))
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: CommandPanelView.controlGap) {
                    Spacer(minLength: 0)
                    cancelButton.fixedSize()
                    continueButton.fixedSize()
                }
                VStack(alignment: .trailing, spacing: CommandPanelView.controlGap) {
                    HStack(spacing: CommandPanelView.controlGap) {
                        Spacer(minLength: 0)
                        cancelButton.fixedSize()
                    }
                    HStack(spacing: CommandPanelView.controlGap) {
                        Spacer(minLength: 0)
                        continueButton.fixedSize()
                    }
                }
            }
            .padding(.top, 2)
            .padding(.leading, CommandPanelView.textColumnX)
            .padding(.trailing, CommandPanelView.buttonRowTrailing)
        }
        .padding(.bottom, CommandPanelView.sheetBottom)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("bar.headline.confirm"))
    }

    private var oneTimeBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 10, weight: .semibold))
                .accessibilityHidden(true)
            Text(l10n.tr("bar.confirm.one_time_badge"))
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(Color.uiNotice)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.uiNotice.opacity(0.15), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.uiNotice.opacity(0.35), lineWidth: 0.6))
        .accessibilityElement(children: .combine)
    }

    private var privateBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "eye.slash.fill")
                .font(.system(size: 10, weight: .semibold))
                .accessibilityHidden(true)
            Text(l10n.tr("bar.confirm.private_badge"))
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(Color.orange)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.orange.opacity(0.15), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.6))
        .accessibilityElement(children: .combine)
    }

    private var cancelButton: some View {
        CommandBarTextButton(title: l10n.tr("bar.confirm.cancel"), prominent: false,
                             key: showsEscapeKey ? "esc" : nil) {
            onAnswer(confirmationID, false)
        }
        .accessibilityLabel(l10n.tr("bar.confirm.cancel"))
        .accessibilityHint(l10n.tr("bar.confirm.cancel_hint"))
    }

    private var continueButton: some View {
        CommandBarTextButton(title: l10n.tr("bar.confirm.continue"), prominent: true,
                             key: showsReturnKey ? "↩" : nil) {
            onAnswer(confirmationID, true)
        }
        .accessibilityLabel(l10n.tr("bar.confirm.continue"))
        .accessibilityHint(l10n.tr("bar.confirm.continue_hint"))
    }
}

private struct CommandBarAttemptRefusedNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.orange)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.orange.opacity(0.38), lineWidth: 0.75))
        .padding(.leading, CommandPanelView.textColumnX)
        .padding(.trailing, CommandPanelView.sheetTextTrailing)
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
    let onAnswer: (UUID, AppleSpeechChoice) -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        micOffBadge.fixedSize()
                        recipientBadge.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        micOffBadge.fixedSize()
                        recipientBadge.fixedSize()
                    }
                }
                Text(l10n.tr("speech.consent.title"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(l10n.tr("speech.consent.body"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CommandPanelView.textColumnX)
            .padding(.trailing, CommandPanelView.sheetTextTrailing)

            if attemptRefused {
                CommandBarAttemptRefusedNote(text: l10n.tr("speech.consent.attempt_refused"))
            }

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
            }
            .padding(.top, 2)
            .padding(.leading, CommandPanelView.textColumnX)
            .padding(.trailing, CommandPanelView.buttonRowTrailing)
        }
        .padding(.bottom, CommandPanelView.sheetBottom)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("speech.consent.title"))
    }

    private var micOffBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 10, weight: .semibold))
                .accessibilityHidden(true)
            Text(l10n.tr("speech.consent.mic_off"))
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(Color.orange)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.orange.opacity(0.15), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.6))
        .accessibilityElement(children: .combine)
    }

    private var recipientBadge: some View {
        Text(l10n.tr("speech.consent.recipient_badge"))
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.uiNotice)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.uiNotice.opacity(0.15), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.uiNotice.opacity(0.35), lineWidth: 0.6))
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
    @State private var showTopFade = false
    @State private var showBottomFade = false
    private let space = "commandBarScroll"

    static func edges(offset: CGFloat, contentHeight: CGFloat, maxHeight: CGFloat) -> Edges {
        guard contentHeight > maxHeight else { return Edges() }
        return Edges(top: offset < -0.5, bottom: contentHeight + offset > maxHeight + 0.5)
    }

    var body: some View {
        let overflows = contentHeight > maxHeight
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
                                   maxHeight: maxHeight)
                    }) { edges in
                        if showTopFade != edges.top { showTopFade = edges.top }
                        if showBottomFade != edges.bottom { showBottomFade = edges.bottom }
                    }
            }
            .coordinateSpace(name: space)
            .scrollIndicators(overflows ? .automatic : .never)
            .scrollDisabled(!overflows)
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
            .onAppear { scrollToPinned(proxy) }
            .onChange(of: pinnedID) { scrollToPinned(proxy) }
            .onChange(of: contentHeight) { scrollToPinned(proxy) }
            .onChange(of: maxHeight) { scrollToPinned(proxy) }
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
        if field.stringValue != text { field.stringValue = text }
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
            default:
                return false
            }
        }
    }
}
