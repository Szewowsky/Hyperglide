import AppKit
import GlideCore
import SwiftUI
import XCTest
@testable import Glide

/// Render the configurator's own views at matching keyframes, without a screen or a window.
@MainActor
final class AppearanceFilmTests: XCTestCase {
    func testConfiguratorLineStyles() throws {
        let output = ProcessInfo.processInfo.environment["HG_ARROW_FRAMES"].map { URL(fileURLWithPath: $0) }
        let lines = AppearanceStyle.Line.allCases
        let examples: [(HintSampleView.Kind, AppearanceStyle.Motion)] = [
            (.arrow, .smooth), (.steps, .springy), (.box, .smooth), (.circle, .trail),
            (.highlight, .smooth), (.path, .trail), (.arrow, .instant)
        ]
        AppLocalization.shared.setSelection(.polish)
        defer { AppLocalization.shared.resetToSystem() }
        for (index, example) in examples.enumerated() {
            let (kind, motion) = example
            func scene(_ replay: Int) -> some View {
                VStack(spacing: 4) {
                    ForEach(lines, id: \.self) { line in
                        let style = Self.look(line, motion)
                        HStack(spacing: 6) {
                            VStack(alignment: .leading) {
                                Text(AppearanceCopy.name(line)).bold()
                                Text(AppearanceCopy.name(kind))
                                Text(AppearanceCopy.name(motion)).foregroundStyle(.secondary)
                            }.frame(width: 108, alignment: .leading)
                            ForEach([false, true], id: \.self) { light in
                                AppearanceStage(style: style, kind: kind, replay: replay, light: .constant(light),
                                                compact: true, onReplay: {}).frame(width: 416)
                            }
                        }
                    }
                }.font(.system(size: 13)).padding(8).background(SettingsTheme.canvas).environment(\.colorScheme, .dark)
            }
            let host = NSHostingView(rootView: scene(0))
            host.frame = CGRect(x: 0, y: 0, width: 968, height: 912)
            host.layoutSubtreeIfNeeded()
            host.rootView = scene(1)
            host.layoutSubtreeIfNeeded()
            func canvases(_ view: NSView) -> [HintSampleCanvas] {
                if let canvas = view as? HintSampleCanvas { return [canvas] }
                return view.subviews.flatMap(canvases)
            }
            let samples = canvases(host)
            XCTAssertEqual(samples.count, lines.count * 2)
            var tracks: [(CALayer, CAKeyframeAnimation, Double)] = []
            func take(_ layer: CALayer, start: Double) {
                for key in layer.animationKeys() ?? [] {
                    if let track = layer.animation(forKey: key) as? CAKeyframeAnimation {
                        tracks.append((layer, track, start))
                    }
                }
                layer.sublayers?.forEach { take($0, start: start) }
                if let mask = layer.mask { take(mask, start: start) }
            }
            for sample in samples {
                let first = tracks.count
                take(try XCTUnwrap(sample.layer), start: 0)
                guard let start = tracks[first...].map({ $0.1.beginTime }).min() else {
                    XCTFail("No replay for \(kind)")
                    continue
                }
                for i in first..<tracks.count { tracks[i].2 = start }
            }
            guard let output else { continue }
            for frame in 0..<24 {
                try autoreleasepool {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    for (layer, track, start) in tracks {
                        let values = try XCTUnwrap(track.values)
                        let progress = (Double(frame) / 18 - (track.beginTime - start)) / track.duration
                        let i = Int((min(1, max(0, progress)) * Double(values.count - 1)).rounded())
                        layer.setValue(values[i], forKeyPath: try XCTUnwrap(track.keyPath))
                    }
                    CATransaction.commit()
                    let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    try data.write(to: output.appendingPathComponent(String(format: "%04d.png", index * 24 + frame)))
                }
            }
        }
    }

    private static func look(_ line: AppearanceStyle.Line, _ motion: AppearanceStyle.Motion) -> AppearanceStyle {
        var look = AppearanceStyle(showsOrb: false)
        look.line = line
        look.motion = motion
        return look
    }
}
