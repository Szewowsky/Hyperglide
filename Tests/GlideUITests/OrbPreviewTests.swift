import AppKit
import SwiftUI
import XCTest
import GlideCore
@testable import Glide

/// The orb's label, Stop and bubble on a light and a dark desktop. PNGs only when `GLIDE_ORB_PREVIEWS` names a folder.
@MainActor
final class OrbPreviewTests: XCTestCase {
    private static let short = "Gotowe. Faktura poszła do Anny."
    private static let long = """
    Sprawdziłem wszystkie trzy arkusze. W styczniu wydatki na reklamy wzrosły o 18%, ale koszt jednego zapisu spadł z 14 zł do 11 zł.

    Najlepiej działa film o `Hyperglide`. Reklamy z grafiką można wyłączyć, bo od dwóch tygodni nie dają zapisów. Zostawiłem w arkuszu trzy uwagi:

    1. Kampania „Kurs” ma zły link w drugiej reklamie.
    2. Budżet na luty nie jest jeszcze wpisany.
    3. W kolumnie F są dwie różne waluty.

    Mogę poprawić link i walutę od razu.
    """

    private func stage(_ state: OrbState, _ text: String?, _ symbol: String, stop: Bool) -> OrbStageModel {
        let model = OrbStageModel()
        model.state = state
        model.label = text.map { .init(text: $0, symbol: symbol) }
        model.showsStop = stop
        return model
    }

    private func bubble(_ text: String, writing: Bool = false, expanded: Bool = false, status: OrbStageModel.Label? = nil) -> OrbBubbleModel {
        let model = OrbBubbleModel()
        model.text = text
        let fit = OrbBubbleCard.fit(text)
        model.width = writing ? OrbBubbleCard.widest : fit.width
        model.isOneLine = fit.oneLine && !writing
        model.isWriting = writing
        model.isExpanded = expanded
        model.status = status
        model.isOpen = true
        return model
    }

    private func clasp(_ model: OrbStageModel) -> OrbStageModel {
        model.style.orb = .clasp
        return hovered(model)
    }

    private func hovered(_ model: OrbStageModel) -> OrbStageModel {
        model.showsOpener = true
        return model
    }

    private func pinned(_ model: OrbBubbleModel) -> OrbBubbleModel {
        model.isPinned = true
        return model
    }

    private struct Desk: View {
        let dark: Bool
        let stage: OrbStageModel
        let bubble: OrbBubbleModel?
        let size: CGSize

        var body: some View {
            ZStack(alignment: .top) {
                Rectangle().fill(LinearGradient(colors: dark ? [Color(white: 0.09), Color(white: 0.17)] : [.white, Color(white: 0.9)],
                                                startPoint: .top, endPoint: .bottom))
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(0..<24, id: \.self) { row in
                        RoundedRectangle(cornerRadius: 3).fill(Color.gray.opacity(0.28)).frame(width: CGFloat(300 - (row * 37) % 120), height: 8)
                    }
                }.padding(.top, 14)
                OrbStage(model: stage).frame(width: OrbStage.windowSize(stage.body).width, height: OrbStage.windowSize(stage.body).height)
                    .offset(y: 19 - (OrbStage.windowSize(stage.body).height - 44) / 2)
                if let bubble {
                    OrbBubbleCard(model: bubble)
                        .frame(width: bubble.width + 2 * OrbBubbleCard.margin)
                        .offset(y: 19 + 44 + OrbPlacement.bubbleGap - OrbBubbleCard.margin)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipped()
        }
    }

    func testPictures() async throws {
        usePolishInterface()
        let cases: [(String, OrbStageModel, OrbBubbleModel?, CGFloat)] = [
            ("1-spoczynek", stage(.idle, nil, "", stop: false), nil, 130),
            ("2-slucham", stage(.listening(level: 0.6), "Słucham", "mic.fill", stop: true), nil, 130),
            ("2-najechana", hovered(stage(.idle, nil, "", stop: false)), nil, 130),
            ("2-klamra", clasp(stage(.listening(level: 0.6), "Słucham", "mic.fill", stop: true)), nil, 130),
            ("3-praca", stage(.acting, "Klikam „Wyślij fakturę”", "cursorarrow.rays", stop: true), nil, 130),
            ("4-zgoda", stage(.asking, "Czekam na zgodę", "questionmark.circle.fill", stop: true), nil, 130),
            ("5-blad", stage(.failed, "Nie udało się", "exclamationmark.triangle.fill", stop: false), nil, 130),
            ("6-krotki", stage(.done, nil, "", stop: false), bubble(Self.short), 170),
            ("6-przypiety", stage(.idle, nil, "", stop: false), pinned(bubble("Gotowe.\nFaktura poszła do Anny, a kopia do Ciebie.")), 170),
            ("7-pisze", stage(.answering, nil, "", stop: true),
             bubble("Sprawdziłem wszystkie trzy arkusze. W styczniu wydatki na reklamy", writing: true,
                    status: .init(text: "Odpowiadam", symbol: "text.bubble.fill")), 200),
            ("8-dlugi", stage(.done, nil, "", stop: false), bubble(Self.long), 230),
            ("9-rozwiniety", stage(.idle, nil, "", stop: false), bubble(Self.long, expanded: true), 460),
        ]
        let folder = ProcessInfo.processInfo.environment["GLIDE_ORB_PREVIEWS"].map { URL(fileURLWithPath: $0) }
        for dark in [false, true] {
            for (name, stage, bubble, height) in cases {
                let size = NSSize(width: 420, height: height)
                let host = NSHostingView(rootView: Desk(dark: dark, stage: stage, bubble: bubble, size: size))
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(folder == nil ? 20 : 350))
                host.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                rep.size = size
                host.cacheDisplay(in: host.bounds, to: rep)
                guard let folder else { continue }
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try png.write(to: folder.appendingPathComponent("\(name)-\(dark ? "ciemne" : "jasne").png"))
            }
        }
    }
}
