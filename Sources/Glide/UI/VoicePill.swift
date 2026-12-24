import GlideCore
import SwiftUI

/// The compact push-to-talk surface. Only the meter redraws at microphone speed.
struct VoicePill: View {
    @ObservedObject var meter: CommandPanelVoiceMeter
    let finish: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var l10n = AppLocalization.shared

    static let size = CGSize(width: 148, height: 54)
    private static let intensity: [CGFloat] = [
        0.08, 0.17, 0.28, 0.42, 0.25, 0.34, 0.57, 0.36, 0.71, 1, 0.70,
        0.39, 0.28, 0.44, 0.30, 0.52, 0.63, 0.36, 0.24, 0.13, 0.05
    ]

    /// Sample the recent level history outward from the peak. Silence is a quiet dotted line.
    static func heights(_ history: [CGFloat]) -> [CGFloat] {
        intensity.enumerated().map { index, gain in
            let sample = abs(index - 9) / 2
            guard history.indices.contains(sample), history[sample].isFinite else { return 2.5 }
            return 2.5 + 32 * gain * sqrt(min(1, max(0, history[sample])))
        }
    }

    var body: some View {
        let heights = Self.heights(meter.history)
        let ink = Color(red: 1, green: 0.982, blue: 0.89)
        Button(action: finish) {
            HStack(spacing: 6) {
                HStack(spacing: 2.5) {
                    ForEach(heights.indices, id: \.self) { index in
                        Capsule().fill(ink)
                            .frame(width: 2.5, height: heights[index])
                    }
                }
                Circle()
                    .fill(ink)
                    .frame(width: 7, height: 7)
                    .shadow(color: ink.opacity(0.35 + Double(meter.level) * 0.45), radius: 3)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.085), value: heights)
            .frame(width: Self.size.width, height: Self.size.height)
            .background(LinearGradient(colors: [Color(white: 0.115), Color(white: 0.045)],
                                       startPoint: .top, endPoint: .bottom), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.75))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(l10n.tr("voice_pill.a11y_label"))
        .accessibilityHint(l10n.tr("voice_pill.a11y_hint"))
        .inWindowHint(l10n.tr("voice_pill.help"))
    }
}
