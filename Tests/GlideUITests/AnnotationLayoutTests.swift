import AppKit
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

@MainActor
final class AnnotationLayoutTests: XCTestCase {
    private final class Controls: ElementResolving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1200, height: 900),
                                   size: CGSize(width: 1200, height: 900))
        var lastObservation: ScreenObservation? { nil }
        var role = "AXButton"
        var label = "  Wyślij   teraz "
        func resolve(elementID: Int) -> ResolvedElement? {
            let frame = CGRect(x: 300, y: 240, width: 120, height: 44)
            let info = UIElementInfo(id: elementID, role: role, label: label, value: "private-value", frame: frame)
            return ResolvedElement(info: info, axElement: nil, pid: 0)
        }
    }

    private func pill(_ plan: OverlayAnnotationPlan?) throws -> (text: String, frame: CGRect) {
        try XCTUnwrap(plan?.elements.compactMap { part -> (String, CGRect)? in
            if case let .pill(text, rect) = part { return (text, rect) }
            return nil
        }.first)
    }

    func testRealCommandsBecomeOneCaptionedLayerWithoutUsingFieldValues() async throws {
        usePolishInterface()
        let suite = "app.glide.tests.drawings-\(UUID())"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mode = GlideStudioMode(defaults: defaults)
        let overlay = OverlayController(studioMode: mode, offscreen: true)
        let controls = Controls()
        let executor = ActionExecutor(resolver: controls, overlay: overlay,
                                      settings: AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"]))
        func run(_ line: String) async throws -> String {
            guard case let .action(action) = ActionParser.parse(line: line) else {
                XCTFail(line)
                return ""
            }
            executor.enqueue(action)
            await executor.drain()
            XCTAssertEqual(executor.takeFeedback(), [])
            XCTAssertEqual(overlay.annotationCountForTesting, 1)
            let plan = try XCTUnwrap(overlay.plansForTesting.first)
            let title = try pill(plan).text
            let layer = OverlayDrawing.makeLayer(for: plan, scale: 2, animated: false, presentationMode: mode.isActive)
            let caption = try XCTUnwrap(layer.sublayers?.last?.sublayers?.last as? CATextLayer)
            XCTAssertEqual((caption.string as? NSAttributedString)?.string, title)
            XCTAssertFalse(title.contains("private-value"))
            XCTAssertFalse(overlay.isWindowsShownForTesting)
            return title
        }
        let fallback = try await run("circle #8")
        XCTAssertEqual(fallback, "Wyślij teraz")
        let same = try await run("box #8")
        XCTAssertEqual(same, fallback)
        let first = try await run("arrow #8 \"Tutaj wyślesz projekt\"")
        XCTAssertEqual(first, "Tutaj wyślesz projekt")
        mode.isManual = true
        let replacement = try await run("highlight 302,240,120,44")
        XCTAssertEqual(replacement, first)
        XCTAssertEqual(overlay.plansForTesting.first?.kind, .highlight)
        let edited = try await run("box #8 \"Sprawdź ten przycisk\"")
        XCTAssertEqual(edited, "Sprawdź ten przycisk")
        for (role, label, expected) in [("AXTextField", "Prywatne", "Pole tekstowe"),
                                        ("AXSecureTextField", "Hasło", "Pole tekstowe"),
                                        ("AXButton", "a@example.com", "Ten obszar"),
                                        ("AXStaticText", "Prywatne", "Ten obszar")] {
            overlay.clearAnnotations()
            controls.role = role
            controls.label = label
            let safe = try await run("highlight #8")
            XCTAssertEqual(safe, expected)
        }
    }

    func testNeighborLabelsStaySeparateThroughPresentationModeAndScreenRebuild() throws {
        let mode = GlideStudioMode(defaults: InMemoryDefaults())
        let overlay = OverlayController(studioMode: mode, offscreen: true)
        let a = CGRect(x: 320, y: 235, width: 42, height: 36)
        let left = overlay.showAnnotation(.init(kind: .circle, rect: a, points: [], label: "Ustawienia dźwięku", color: nil))
        let right = overlay.showAnnotation(.init(kind: .box, rect: a.offsetBy(dx: 50, dy: 0), points: [], label: "Wybierz głos", color: nil))
        for studio in [false, true] {
            mode.isManual = studio
            overlay.rebuildWindowsForTesting()
            XCTAssertEqual(overlay.annotationCountForTesting, 2)
            let first = try pill(overlay.currentPlanForTesting(left))
            let second = try pill(overlay.currentPlanForTesting(right))
            XCTAssertFalse(first.frame.intersects(second.frame))
        }
        let changed = overlay.showAnnotation(.init(kind: .highlight, rect: a, points: [], label: "Zmieniony opis", color: nil))
        XCTAssertEqual(left, changed)
        XCTAssertEqual(overlay.annotationCountForTesting, 2)
        XCTAssertEqual(try pill(overlay.currentPlanForTesting(left)).text, "Zmieniony opis")
        overlay.removeAnnotation(left)
        XCTAssertNotNil(overlay.currentPlanForTesting(right))
    }

    func testNotesPathsAndNestedControlsRemainIndependent() {
        let rect = CGRect(x: 210, y: 225, width: 110, height: 32)
        let mark = ResolvedAnnotation(kind: .arrow, rect: rect, points: [], label: "Wybierz", color: nil, elementID: 5)
        for kind in [Annotation.Kind.note, .path] {
            var other = mark
            other.kind = kind
            XCTAssertFalse(mark.marksSameTarget(as: other))
            XCTAssertFalse(other.marksSameTarget(as: mark))
        }
        var other = mark
        other.elementID = 6
        other.rect = rect.insetBy(dx: -10, dy: -12)
        XCTAssertFalse(mark.marksSameTarget(as: other))
        other.elementID = 5
        other.rect = rect.offsetBy(dx: 200, dy: 0)
        XCTAssertFalse(mark.marksSameTarget(as: other))
    }

    func testStepNumbersFollowTargetOrderNotRedrawsNotesOrStudioToggles() throws {
        let mode = GlideStudioMode(defaults: InMemoryDefaults())
        let overlay = OverlayController(studioMode: mode, offscreen: true)
        func add(_ x: CGFloat, _ name: String, kind: Annotation.Kind = .box) -> UUID {
            overlay.showAnnotation(.init(kind: kind, rect: CGRect(x: x, y: 200, width: 70, height: 24),
                                         points: [], label: name, color: nil))
        }
        let first = add(410, "Model")
        let note = add(100, "Opis", kind: .note)
        XCTAssertNil(overlay.currentPlanForTesting(first)?.step)
        let second = add(290, "Krok 2: Poziom", kind: .highlight)
        let third = add(540, "3. Wyślij", kind: .arrow)
        XCTAssertEqual(overlay.plansForTesting.compactMap(\.step), [1, 2, 3])
        XCTAssertNil(overlay.currentPlanForTesting(note)?.step)
        XCTAssertEqual(try pill(overlay.currentPlanForTesting(second)).text, "Poziom")
        XCTAssertEqual(try pill(overlay.currentPlanForTesting(third)).text, "Wyślij")
        XCTAssertEqual(add(290, "Wysoki", kind: .circle), second)
        mode.isManual = true
        overlay.rebuildWindowsForTesting()
        for (index, id) in [first, second, third].enumerated() {
            let plan = try XCTUnwrap(overlay.currentPlanForTesting(id))
            let group = OverlayDrawing.makeLayer(for: plan, scale: 2, animated: false, presentationMode: true)
            let number = try XCTUnwrap(group.sublayers?.last?.sublayers?.first as? CATextLayer)
            XCTAssertEqual((number.string as? NSAttributedString)?.string, String(index + 1))
        }
        overlay.removeAnnotation(second)
        XCTAssertEqual(overlay.plansForTesting.compactMap(\.step), [1, 2])
        overlay.removeAnnotation(third)
        XCTAssertNil(overlay.currentPlanForTesting(first)?.step)
        overlay.clearAnnotations()
        XCTAssertNil(overlay.currentPlanForTesting(add(620, "Samodzielny cel"))?.step)
    }
}
