import GlideCore
import SwiftUI

/// The ⌘D long-dictation card: the live words top left, a dot and the elapsed time top right, and a soft
/// glowing mound of monospace glyphs along the bottom that follows the microphone; as words are
/// recognized, grains stream from the mound into them. The stop button calls `finish`.
///
/// Fixed 440×136 and always dark graphite (rounded 22 pt, hairline border), so it reads the same on light
/// and dark backgrounds. Frames are drawn by a 30 fps TimelineView only while the card is on screen;
/// with Reduce Motion it redraws twice a second, holds the mound still and shows words without flight.
struct GlyphDictationView: View {
    static let size = GlyphDictationStyle.size

    let transcript: String
    let meter: CommandPanelVoiceMeter
    let finish: () -> Void
    private let reduceMotionOverride: Bool?

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var engine = GlyphDictationEngine()
    @State private var finishing = false
    @State private var onScreen = false

    init(transcript: String, meter: CommandPanelVoiceMeter, finish: @escaping () -> Void) {
        self.init(transcript: transcript, meter: meter, reduceMotion: nil, finish: finish)
    }

    /// `reduceMotion` overrides the system setting (tests).
    init(transcript: String, meter: CommandPanelVoiceMeter, reduceMotion: Bool?, finish: @escaping () -> Void) {
        self.transcript = transcript
        self.meter = meter
        self.reduceMotionOverride = reduceMotion
        self.finish = finish
    }

    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

    var body: some View {
        let reduce = reduceMotion
        GlyphDictationChrome(
            card: TimelineView(.animation(minimumInterval: reduce ? 0.5 : 1.0 / 30, paused: !onScreen)) { timeline in
                // The meter is read per frame, not observed: its ~20 Hz updates must not rebuild the card.
                GlyphDictationCard(engine: engine, transcript: transcript, history: meter.history,
                                   now: timeline.date.timeIntervalSinceReferenceDate, reduceMotion: reduce)
            },
            button: GlyphStopButton(finishing: finishing, action: stop))
            .onAppear { onScreen = true }
            .onDisappear { onScreen = false }
    }

    private func stop() {
        if Self.finishOnce(engine, at: Date().timeIntervalSinceReferenceDate, call: finish) { finishing = true }
    }

    /// The stop button's press: calls `finish` exactly once per take, however often it is pressed.
    @discardableResult
    static func finishOnce(_ engine: GlyphDictationEngine, at now: TimeInterval, call finish: () -> Void) -> Bool {
        guard engine.finish(at: now) else { return false }
        finish()
        return true
    }
}

/// The compact variant shares the real transcript, meter and glyph renderer with classic dictation.
struct HybridDictation: View {
    @ObservedObject var model: CommandPanelModel
    let meter: CommandPanelVoiceMeter
    @State private var engine = GlyphDictationEngine()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.commandBarAnimates) private var animates
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 0.5 : 1.0 / 24, paused: !animates)) { timeline in
            GlyphDictationCard(engine: engine, transcript: model.liveTranscript ?? "", history: meter.history,
                               now: timeline.date.timeIntervalSinceReferenceDate, reduceMotion: reduceMotion,
                               hybridPrompt: l10n.format("dictation.hybrid_prompt", model.pauseText))
        }
        .inWindowHint(l10n.format("dictation.hybrid_help", model.pauseText))
    }
}

/// One frame of the card, for offscreen renders: the same chrome, card and button at a fixed moment.
struct GlyphDictationStill: View {
    let engine: GlyphDictationEngine
    let transcript: String
    let history: [CGFloat]
    let now: TimeInterval
    var reduceMotion = false

    var body: some View {
        GlyphDictationChrome(
            card: GlyphDictationCard(engine: engine, transcript: transcript, history: history, now: now, reduceMotion: reduceMotion),
            button: GlyphStopButton(finishing: engine.finishedAt != nil, action: {}))
    }
}

enum GlyphDictationInk {
    static let card = Color(white: 0.107)
    static let words = Color(white: 0.957).opacity(0.92)
    static let grain = Color(white: 0.957)
    static let muted = Color(white: 0.54)
    static let button = Color(white: 0.171)
}

/// Background, border and the fixed footprint shared by the live card and stills.
private struct GlyphDictationChrome<Card: View, StopButton: View>: View {
    let card: Card
    let button: StopButton
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: GlyphDictationStyle.cornerRadius, style: .continuous)
        ZStack(alignment: .topLeading) {
            card
            button.offset(x: GlyphDictationStyle.size.width - 14 - GlyphStopButton.diameter,
                          y: GlyphDictationStyle.size.height - 21 - GlyphStopButton.diameter)
        }
        .frame(width: GlyphDictationStyle.size.width, height: GlyphDictationStyle.size.height, alignment: .topLeading)
        .background(GlyphDictationInk.card, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.13), .white.opacity(0.05)],
                                                   startPoint: .top, endPoint: .bottom), lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("dictation.a11y_label"))
    }
}

/// Words, status and the glyph mound at one moment.
struct GlyphDictationCard: View {
    let engine: GlyphDictationEngine
    let transcript: String
    let history: [CGFloat]
    let now: TimeInterval
    let reduceMotion: Bool
    var hybridPrompt: String?
    @ObservedObject private var l10n = AppLocalization.shared

    private var hybrid: Bool { hybridPrompt != nil }
    private var inset: CGFloat { hybrid ? 46 : 0 }

    var body: some View {
        let _ = engine.sync(transcript, now: now)
        let started = engine.startedAt ?? now
        let finishedAt = engine.finishedAt
        let elapsed = (finishedAt ?? now) - started
        let lines = min(GlyphDictationStyle.maxLines, max(1, engine.layout.lineCount))
        let height = hybrid ? 108 + CGFloat(lines - 1) * GlyphDictationStyle.lineHeight : GlyphDictationStyle.size.height
        ZStack(alignment: .topLeading) {
            Canvas { context, size in
                draw(in: &context, size: size)
            } symbols: {
                ForEach(GlyphMound.alphabet.indices, id: \.self) { index in
                    Text(String(GlyphMound.alphabet[index]))
                        .font(.system(size: 7.8, weight: .medium, design: .monospaced))
                        .foregroundColor(GlyphDictationInk.grain)
                        .tag(index)
                }
            }
            .accessibilityHidden(true)

            Color.clear
                .frame(width: GlyphDictationStyle.textFrame.width, height: GlyphDictationStyle.textFrame.height)
                .offset(x: GlyphDictationStyle.textFrame.minX + inset, y: GlyphDictationStyle.textFrame.minY)
                .accessibilityElement()
                .accessibilityLabel(l10n.tr("dictation.a11y_text_label"))
                .accessibilityValue(transcript.isEmpty ? (hybridPrompt ?? l10n.tr("dictation.a11y_listening_value")) : transcript)
                .accessibilityAddTraits(.updatesFrequently)

            status(elapsed: elapsed, finishing: finishedAt.map { now - $0 })
        }
        .frame(width: hybrid ? nil : GlyphDictationStyle.size.width, height: height, alignment: .topLeading)
    }

    private func status(elapsed: TimeInterval, finishing: TimeInterval?) -> some View {
        // Solid while listening; a slow pulse while the last words are being transcribed.
        var pulse = 1.0
        if let since = finishing {
            pulse = reduceMotion ? 0.6 : 0.3 + 0.7 * (0.5 + 0.5 * cos(since * 2 * Double.pi / 1.1))
        }
        let clock = GlyphDictationEngine.clock(elapsed)
        return HStack(spacing: 5) {
            Circle().fill(hybrid ? Color.uiAccent : GlyphDictationInk.grain)
                .frame(width: 5, height: 5).opacity(pulse)
            Text(clock).font(.system(size: 11).monospacedDigit()).foregroundColor(GlyphDictationInk.muted)
        }
        .frame(height: GlyphDictationStyle.lineHeight)
        .padding(.trailing, 19)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .offset(y: 15)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(l10n.tr(finishing == nil ? "dictation.a11y_time" : "dictation.a11y_finishing"))
        .accessibilityValue(clock)
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let started = engine.startedAt ?? now
        let t = now - started
        let still = reduceMotion
        let env = GlyphMound.envelope(elapsed: t, sinceFinish: engine.finishedAt.map { now - $0 },
                                      speech: GlyphMound.speech(history))

        // Mound and sparks: one tuned additive bloom when animating; no blur or offscreen layer under Reduce Motion.
        let mound = CGSize(width: hybrid ? min(282, size.width) : size.width, height: size.height)
        func drawMoundAndSparks(in layer: inout GraphicsContext) {
            var symbols = [GraphicsContext.ResolvedSymbol?](repeating: nil, count: GlyphMound.alphabet.count)
            GlyphMound.forEachCell(size: mound, t: t, envelope: hybrid ? env * 0.74 : env, still: still, history: history) { cell in
                let index = cell.glyph
                guard symbols.indices.contains(index) else { return }
                let symbol: GraphicsContext.ResolvedSymbol
                if let cached = symbols[index] {
                    symbol = cached
                } else {
                    guard let resolved = layer.resolveSymbol(id: index) else { return }
                    symbols[index] = resolved
                    symbol = resolved
                }
                layer.opacity = cell.alpha
                layer.draw(symbol, at: CGPoint(x: cell.x + (size.width - mound.width) / 2, y: cell.y), anchor: .center)
            }
            guard !still else { return }
            layer.opacity = 1
            for (index, word) in engine.words.enumerated() where word.flies {
                guard now >= word.arrival, now < word.arrival + GlyphSparks.lifetime,
                      let target = engine.wordRect(index, now: now, reduceMotion: false) else { continue }
                GlyphSparks.forEachSpark(of: word, target: target.offsetBy(dx: inset, dy: 0), size: size, now: now, startedAt: started) { spark in
                    if let tail = spark.tail {
                        var streak = Path()
                        streak.move(to: tail)
                        streak.addLine(to: spark.head)
                        layer.stroke(streak, with: .linearGradient(
                            Gradient(colors: [GlyphDictationInk.grain.opacity(0), GlyphDictationInk.grain.opacity(0.4 * spark.alpha)]),
                            startPoint: tail, endPoint: spark.head), lineWidth: spark.size * 0.7)
                    }
                    layer.fill(Path(CGRect(x: spark.head.x - spark.size / 2, y: spark.head.y - spark.size / 2,
                                           width: spark.size, height: spark.size)),
                               with: .color(GlyphDictationInk.grain.opacity(spark.alpha)))
                }
            }
        }
        if still {
            drawMoundAndSparks(in: &context)
            context.opacity = 1
        } else {
            var glow = context
            glow.addFilter(.shadow(color: GlyphDictationInk.grain.opacity(0.78), radius: 3.8, blendMode: .plusLighter))
            glow.drawLayer { layer in
                drawMoundAndSparks(in: &layer)
            }
        }

        // Words on top of the mound, so the text always stays readable.
        let frame = GlyphDictationStyle.textFrame
        var text = context
        if hybrid {
            for (index, h) in CommandBarWaveform.heights(history: history).enumerated() {
                let bar = CGRect(x: 20 + CGFloat(index) * 2.85, y: 25 - h * 0.37, width: 1.8, height: h * 0.74)
                context.fill(Path(roundedRect: bar, cornerRadius: 0.9), with: .color(.uiAccent))
            }
            text.translateBy(x: inset, y: 0)
        }
        text.clip(to: Path(frame.insetBy(dx: -4, dy: -3)))
        let placeholder = GlyphWordLook.placeholderOpacity(engine.words, now: now, reduceMotion: reduceMotion)
        if placeholder > 0.01 {
            text.opacity = placeholder
            text.draw(Text(hybridPrompt ?? l10n.tr("dictation.placeholder")).font(.system(size: GlyphDictationStyle.fontSize)).foregroundColor(GlyphDictationInk.muted),
                      at: CGPoint(x: frame.minX, y: frame.minY + GlyphDictationStyle.lineHeight / 2), anchor: .leading)
        }
        let truncated = engine.layout.hiddenLines > 0
        for (index, word) in engine.words.enumerated() {
            guard let rect = engine.wordRect(index, now: now, reduceMotion: reduceMotion) else { continue }
            let look = GlyphWordLook.at(word, now: now, reduceMotion: reduceMotion)
            // Earlier text continues above the window: its top line fades to say so.
            let fade = truncated ? GlyphMath.smooth(Double(rect.minY - frame.minY + GlyphDictationStyle.lineHeight * 0.6)
                                                    / Double(GlyphDictationStyle.lineHeight * 1.2)) : 1
            let opacity = look.opacity * fade
            guard opacity > 0.01 else { continue }
            var wordContext = text
            wordContext.opacity = opacity
            if look.blur > 0.05 { wordContext.addFilter(.blur(radius: CGFloat(look.blur))) }
            wordContext.draw(Text(word.text).font(.system(size: GlyphDictationStyle.fontSize)).foregroundColor(GlyphDictationInk.words),
                             at: CGPoint(x: rect.minX, y: rect.midY), anchor: .leading)
            if hybrid, index == engine.words.count - 1, look.opacity > 0.9 {
                text.fill(Path(CGRect(x: rect.maxX + 2, y: rect.midY - 8, width: 1.5, height: 16)), with: .color(.uiAccent))
            }
        }
    }
}

/// 41 pt round stop button; after a press it shows three dots and ignores further presses.
struct GlyphStopButton: View {
    static let diameter: CGFloat = 41
    let finishing: Bool
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(GlyphDictationInk.button)
                if finishing {
                    HStack(spacing: 3) {
                        ForEach(0..<3, id: \.self) { _ in
                            Circle().fill(GlyphDictationInk.grain).frame(width: 3.5, height: 3.5)
                        }
                    }
                } else {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(GlyphDictationInk.grain)
                        .frame(width: 11, height: 11)
                }
            }
            .frame(width: Self.diameter, height: Self.diameter)
            .contentShape(Circle())
        }
        .buttonStyle(GlyphPressStyle())
        .disabled(finishing)
        .accessibilityLabel(l10n.tr(finishing ? "dictation.a11y_finishing" : "dictation.stop_a11y"))
        .accessibilityHint(finishing ? "" : l10n.tr("dictation.stop_hint"))
        .inWindowHint(l10n.tr("dictation.stop_help"))
    }
}

private struct GlyphPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .brightness(configuration.isPressed ? 0.06 : 0)
    }
}
