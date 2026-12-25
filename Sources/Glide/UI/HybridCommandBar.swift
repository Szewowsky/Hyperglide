import GlideCore
import SwiftUI

/// The question and answer stay on the same baseline when the microphone opens.
struct HybridCommandBar: View {
    @ObservedObject var model: CommandPanelModel
    let controlHeight: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(spacing: 0) {
            if let reply = model.latestReply {
                let expanded = model.showsHistory
                let available = max(38, model.maxCardHeight - controlHeight - 72)
                header(reply: reply, expanded: expanded)
                if expanded {
                    HybridHistory(messages: model.shownMessages,
                                  isWritingReply: model.isWritingReply,
                                  maxHeight: min(available, CommandPanelView.historyMaxHeight))
                } else {
                    CommandBarFadingScroll(maxHeight: min(available, CommandPanelView.replyMaxHeight), fade: 12, pinnedID: nil) {
                        HybridAnswer(message: reply, isStreaming: model.isWritingReply)
                            .padding(.horizontal, 21)
                    }
                    .id(reply.id)
                }
                Divider().padding(.horizontal, 21).padding(.top, 16)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.showsHistory)
    }

    private func header(reply: CommandPanelModel.Message, expanded: Bool) -> some View {
        let title = expanded ? l10n.tr("bar.history.title") : (model.latestQuestion?.text ?? reply.sourceTitle)
        return HStack(spacing: 6) {
            if model.isHovered {
                CommandBarMinimizeButton(hotKeyName: model.hotKeyName, action: model.onMinimize)
            } else {
                Image(systemName: expanded ? "clock.arrow.circlepath" : "arrow.turn.down.right")
                    .frame(width: 16).accessibilityHidden(true)
            }
            Text(title)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            CommandBarCopyReply(text: reply.text).id(reply.id)
            CommandBarNewThreadButton(disabled: model.phase.isBusy) { model.onNewConversation() }
            Button {
                model.historyExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    if !expanded { Image(systemName: "clock.arrow.circlepath") }
                    Text(l10n.tr(expanded ? "bar.hybrid.collapse" : "bar.history.title"))
                    if expanded { Image(systemName: "chevron.up").font(.system(size: 9, weight: .semibold)) }
                }
                .font(.system(size: 12, weight: .medium))
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(CommandBarPressStyle())
            .accessibilityLabel(l10n.tr(expanded ? "bar.hybrid.collapse_a11y" : "bar.hybrid.expand_a11y"))
        }
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .background(CommandPanelDragArea(onClick: model.onRowClicked, onDragStarted: model.onDragStarted,
                                         onDragEnded: model.onDragEnded))
    }
}

private struct HybridHistory: View {
    let messages: [CommandPanelModel.Message]
    let isWritingReply: Bool
    let maxHeight: CGFloat
    @State private var browsing = false

    var body: some View {
        let turns = HybridTurn.group(messages)
        CommandBarFadingScroll(maxHeight: maxHeight, fade: 12, pinnedID: browsing ? nil : turns.last?.id) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(turns.dropLast()) { turn in
                    HybridEarlierTurn(turn: turn, browsing: $browsing)
                    Divider()
                }
                if let turn = turns.last {
                    // Pin the whole exchange. A multi-view ForEach item scrolls to the question alone.
                    VStack(alignment: .leading, spacing: 12) {
                        if let question = turn.question {
                            Text(question.text)
                                .font(.system(size: 13))
                                .textSelection(.enabled)
                                .padding(.vertical, 7).padding(.horizontal, 12)
                                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        HybridAnswer(message: turn.message, isStreaming: isWritingReply)
                    }
                    .id(turn.id)
                }
            }
            .padding(.horizontal, 21)
        }
    }
}

struct HybridTurn: Identifiable {
    typealias Message = CommandPanelModel.Message
    var id: UUID { message.id }
    let question: Message?
    let message: Message

    /// A steer, a command with no reply, a handover line, or a clip may stand alone between exchanges.
    static func group(_ messages: [Message]) -> [Self] {
        var result: [Self] = []
        for message in messages {
            if message.answers(result.last?.message) {
                let question = result.removeLast().message
                result.append(Self(question: question, message: message))
            } else {
                result.append(Self(question: nil, message: message))
            }
        }
        return result
    }
}

private struct HybridEarlierTurn: View {
    let turn: HybridTurn
    @Binding var browsing: Bool
    @State private var open = true
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        if let question = turn.question {
            Button {
                browsing = true
                open.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "arrow.turn.down.right")
                    Text(question.text)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(CommandBarPressStyle())
            .accessibilityValue(l10n.tr(open ? "bar.hybrid.turn_expanded" : "bar.hybrid.turn_collapsed"))
        }
        if open {
            let item = turn.message
            if item.role == .handover {
                CommandBarHandoverDivider(successorName: item.text)
            } else {
                let prefix = turn.question == nil || item.role == .error ? item.sourceTitle + " · " : ""
                Text(CommandPanelCommandText.attributed(prefix + item.displayText, baseSize: 13, cached: true))
                    .font(.system(size: 13)).lineSpacing(3)
                    .foregroundStyle(item.role == .error ? Color.red : Color.primary.opacity(0.8))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, turn.question == nil ? 0 : 22)
            }
        }
    }
}

struct HybridAnswer: View {
    let message: CommandPanelModel.Message
    var isStreaming = false

    /// Only turn an explicit, consecutive numbered list into badges. Never renumber a reply.
    static func steps(_ text: String) -> [String]? {
        let lines = text.split(whereSeparator: \.isNewline)
        guard (2...20).contains(lines.count) else { return nil }
        var result = [String]()
        for (i, line) in lines.enumerated() {
            let row = line.trimmingCharacters(in: .whitespaces)
            let prefix = String(i + 1)
            guard row.hasPrefix(prefix + ". ") || row.hasPrefix(prefix + ") ") else { return nil }
            let body = row.dropFirst(prefix.count + 2).trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { return nil }
            result.append(body)
        }
        return result
    }

    var body: some View {
        let text = message.displayText
        if let steps = Self.steps(text) {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(steps.indices, id: \.self) { i in
                    HStack(alignment: .top, spacing: 9) {
                        Text(String(i + 1))
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color.uiAccent)
                            .frame(width: 18, height: 18)
                            .background(Color.uiAccent.opacity(0.13), in: Circle())
                            .overlay(Circle().strokeBorder(Color.uiAccent.opacity(0.25), lineWidth: 0.6))
                        line(steps[i])
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        } else {
            line(text)
        }
    }

    private func line(_ value: String) -> some View {
        Text(CommandPanelCommandText.attributed(value, baseSize: 15, cached: !isStreaming))
            .font(.system(size: 15)).foregroundStyle(.primary)
            .lineSpacing(4).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
