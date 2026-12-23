import AppKit
import GlideTestSupport
import SwiftUI
import XCTest
@testable import GlideCore
@testable import Glide

/// Preview 5 Shelf filters, dual entry/type numbering, and inline image caption action on screen offscreen at the
/// minimum window size (656×416) in Polish and English, using isolated temporary storage, studio mode, and a private
/// pasteboard. Read from the accessibility tree; no real services, user profile writes, or implicit copying.
/// Synthetic PNGs are exported only when `GLIDE_AI_CENTER_PREVIEWS` names a folder:
/// `shelf-(pl|en)-all-min.png`, `shelf-(pl|en)-images-caption-min.png`, `shelf-(pl|en)-texts-min.png`.
extension CommandBarComposerSnapshotTests {

    private func makeSyntheticShelfJPEG(color: NSColor, size: NSSize = NSSize(width: 320, height: 200)) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(origin: .zero, size: size).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]))
    }

    private func shelfSidebarRow(badge: String, title: String, source: String, in window: NSWindow) -> BarSnapshotCheck {
        BarSnapshotCheck(what: "sidebar row with '\(badge)', '\(title)', '\(source)' inside window") { elements in
            elements.contains { element in
                guard element.role == NSAccessibility.Role.button.rawValue,
                      element.enabled != false,
                      let label = element.label,
                      label.contains(badge), label.contains(title), label.contains(source)
                else { return false }
                return self.isInsideWindow(element, window)
            }
        }
    }

    private func absentShelfText(_ text: String) -> BarSnapshotCheck {
        BarSnapshotCheck(what: "no element containing '\(text)'") { elements in
            !elements.contains { ($0.label ?? "").contains(text) || ($0.value ?? "").contains(text) }
        }
    }

    private func shelfButtonCount(_ label: String, equals expected: Int) -> BarSnapshotCheck {
        BarSnapshotCheck(what: "exactly \(expected) button(s) labeled '\(label)'") { elements in
            elements.filter { $0.role == NSAccessibility.Role.button.rawValue && $0.label == label }.count == expected
        }
    }

    private func visibleSelectableCaption(_ text: String, in window: NSWindow) -> BarSnapshotCheck {
        BarSnapshotCheck(what: "caption '\(text)' visible and enabled inside window") { elements in
            elements.contains { element in
                element.role == NSAccessibility.Role.staticText.rawValue
                    && element.enabled != false
                    && (element.value == text || element.label == text)
                    && self.isInsideWindow(element, window)
            }
        }
    }

    /// Mixed screenshots and texts at the Shelf's minimum size (656×416) in Polish and English:
    /// - native segmented filter switches All / Images / Texts while preserving original entry and type numbers,
    /// - sidebar rows show both numbers alongside title and source,
    /// - image entries expose one caption button ("Add caption" / "Edit caption") directly near the image with no
    ///   duplicate edit button and an unchanged "To T3" action,
    /// - saving a caption updates the button and text in place without copying to the pasteboard.
    func testNoteShelfFiltersDualNumbersAndImageCaptionAtMinimumSizeInPolishAndEnglish() async throws {
        let previews = try barPreviewFolder()
        let minSize = NoteShelfView.minimumContentSize
        XCTAssertEqual(minSize.width, 656)
        XCTAssertEqual(minSize.height, 416)

        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            AppLocalization.shared.resetToSystem()
        }

        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            AppLocalization.shared.setSelection(lang, preferredLanguages: ["en-US"])
            let language = AppLocalization.shared.language
            func tr(_ key: String) -> String { L10n.tr(key, language: language) }
            func pos(_ position: Int, _ typePosition: Int, image: Bool) -> String {
                L10n.format(image ? "notes.row.position_image" : "notes.row.position_text",
                            language: language, String(position), String(typePosition))
            }

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("glide-shelf-filter-\(code)-\(UUID().uuidString)", isDirectory: true)
            let suiteName = "app.glide.tests.shelf-filter-\(code)-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suiteName), code)
            defaults.removePersistentDomain(forName: suiteName)
            let board = NSPasteboard.withUniqueName()
            board.clearContents()
            board.setString("Zachowaj", forType: .string)
            defer {
                board.releaseGlobally()
                InMemoryDefaults().removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: root)
            }

            let archive = NoteArchive(root: root)
            let studio = GlideStudioMode(defaults: defaults)
            let shelf = NoteShelf(archive: archive, studioMode: studio, offscreen: true, pasteboard: board) { _ in
                XCTFail("\(code): no live capture")
                return .init()
            }
            var t3Invocations = 0
            shelf.onAttachToT3 = { t3Invocations += 1 }

            let base = Date(timeIntervalSince1970: 1_760_000_000)
            let text1Title = lang == .polish ? "Pomysł na intro" : "Intro hook idea"
            let image2Caption = lang == .polish ? "Żółty mikrofon" : "Yellow microphone"
            let text2Title = lang == .polish ? "Rytm montażu" : "Editing pace"
            let text2Quote = lang == .polish ? "Zostaw oddech po pytaniu." : "Leave a breath after the question."

            let image1 = ClipNote(created: base.addingTimeInterval(40), kind: .screen, source: "T3 Code",
                                  caption: "", hasImage: true)
            let text1 = ClipNote(created: base.addingTimeInterval(30), kind: .text, source: "Safari",
                                 caption: text1Title)
            let image2 = ClipNote(created: base.addingTimeInterval(20), kind: .screen, source: "Ego",
                                  caption: image2Caption, hasImage: true)
            let text2 = ClipNote(created: base.addingTimeInterval(10), kind: .selection, source: "Xcode",
                                 caption: text2Title, quote: text2Quote)

            try await archive.save(image1, image: makeSyntheticShelfJPEG(color: .systemOrange))
            try await archive.save(text1)
            try await archive.save(image2, image: makeSyntheticShelfJPEG(color: .systemTeal))
            try await archive.save(text2)
            try await shelf.reload()

            XCTAssertEqual(shelf.filter, .all, code)
            XCTAssertEqual(shelf.visibleRows.map(\.position), [1, 2, 3, 4], code)
            XCTAssertEqual(shelf.visibleRows.map(\.typePosition), [1, 1, 2, 2], code)
            XCTAssertEqual(shelf.visibleRows.map(\.note.id), [image1.id, text1.id, image2.id, text2.id], code)

            let host = NSHostingView(rootView: NoteShelfView(shelf: shelf))
            host.sizingOptions = [.minSize]
            host.frame = NSRect(origin: .zero, size: minSize)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = SettingsTheme.nsCanvas
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.close() }
            host.layoutSubtreeIfNeeded()

            let filterLabels = [tr("notes.filter.all"), tr("notes.filter.images"), tr("notes.filter.texts")]
            await waitForBar("\(code): segmented filter exposes all three options") {
                let texts = AccessibleTexts.all(in: window)
                return filterLabels.allSatisfy { texts.contains($0) }
            }

            let badgeImage1 = pos(1, 1, image: true)
            let badgeText1 = pos(2, 1, image: false)
            let badgeImage2 = pos(3, 2, image: true)
            let badgeText2 = pos(4, 2, image: false)
            let addCaption = tr("notes.detail.add_caption")
            let editCaption = tr("notes.detail.edit_help")

            // 1. All filter at minimum size: Entry 1 (image without caption) shows Add caption and no duplicate edit button.
            try await checkBarPreview("shelf-\(code)-all-min", in: window, to: previews, [
                inside("filter picker", tr("notes.filter.a11y"), window),
                inside("reveal in Finder", tr("notes.detail.reveal_finder"), window),
                shelfSidebarRow(badge: badgeImage1, title: tr("notes.kind.screen"), source: "T3 Code", in: window),
                shelfSidebarRow(badge: badgeText1, title: text1Title, source: "Safari", in: window),
                shelfSidebarRow(badge: badgeImage2, title: image2Caption, source: "Ego", in: window),
                inside("detail position", badgeImage1, window),
                inside("detail image", tr("notes.detail.image_a11y"), window),
                inside("add caption", addCaption, window),
                shelfButtonCount(addCaption, equals: 1),
                shelfButtonCount(editCaption, equals: 0),
                inside("to T3", tr("notes.detail.to_t3"), window),
                inside("copy image", tr("notes.detail.copy_image"), window),
            ]) { window.uiDebugSnapshot(to: $0) }
            XCTAssertEqual(window.contentView?.bounds.width ?? 0, minSize.width, accuracy: 1, "\(code)-all-min")
            XCTAssertEqual(window.contentView?.bounds.height ?? 0, minSize.height, accuracy: 1, "\(code)-all-min")

            // 2. Images filter: original entry & screen numbers stay intact (Entry 3 · Screen 2); caption + Edit caption visible.
            shelf.filter = .images
            shelf.selectedID = image2.id
            XCTAssertEqual(shelf.visibleRows.map(\.position), [1, 3], code)
            XCTAssertEqual(shelf.visibleRows.map(\.typePosition), [1, 2], code)
            XCTAssertEqual(shelf.selected?.id, image2.id, code)
            host.layoutSubtreeIfNeeded()

            try await checkBarPreview("shelf-\(code)-images-caption-min", in: window, to: previews, [
                inside("filter picker", tr("notes.filter.a11y"), window),
                inside("reveal in Finder", tr("notes.detail.reveal_finder"), window),
                shelfSidebarRow(badge: badgeImage1, title: tr("notes.kind.screen"), source: "T3 Code", in: window),
                shelfSidebarRow(badge: badgeImage2, title: image2Caption, source: "Ego", in: window),
                absentShelfText(text1Title),
                absentShelfText(text2Title),
                inside("detail position", badgeImage2, window),
                inside("detail image", tr("notes.detail.image_a11y"), window),
                visibleSelectableCaption(image2Caption, in: window),
                inside("edit caption", editCaption, window),
                shelfButtonCount(editCaption, equals: 1),
                shelfButtonCount(addCaption, equals: 0),
                inside("to T3", tr("notes.detail.to_t3"), window),
                inside("copy image", tr("notes.detail.copy_image"), window),
            ]) { window.uiDebugSnapshot(to: $0) }
            XCTAssertEqual(window.contentView?.bounds.width ?? 0, minSize.width, accuracy: 1, "\(code)-images-caption-min")
            XCTAssertEqual(window.contentView?.bounds.height ?? 0, minSize.height, accuracy: 1, "\(code)-images-caption-min")

            // 3. Texts filter: original entry & text numbers stay intact (Entry 2 · Text 1, Entry 4 · Text 2).
            shelf.filter = .texts
            XCTAssertEqual(shelf.visibleRows.map(\.position), [2, 4], code)
            XCTAssertEqual(shelf.visibleRows.map(\.typePosition), [1, 2], code)
            XCTAssertEqual(shelf.selected?.id, text1.id, code)
            host.layoutSubtreeIfNeeded()

            try await checkBarPreview("shelf-\(code)-texts-min", in: window, to: previews, [
                inside("filter picker", tr("notes.filter.a11y"), window),
                inside("reveal in Finder", tr("notes.detail.reveal_finder"), window),
                shelfSidebarRow(badge: badgeText1, title: text1Title, source: "Safari", in: window),
                shelfSidebarRow(badge: badgeText2, title: text2Title, source: "Xcode", in: window),
                absentShelfText(image2Caption),
                inside("detail position", badgeText1, window),
                visibleSelectableCaption(text1Title, in: window),
                shelfButtonCount(editCaption, equals: 1),
                shelfButtonCount(addCaption, equals: 0),
                shelfButtonCount(tr("notes.detail.to_t3"), equals: 0),
                inside("copy text", tr("notes.detail.copy_text"), window),
            ]) { window.uiDebugSnapshot(to: $0) }
            XCTAssertEqual(window.contentView?.bounds.width ?? 0, minSize.width, accuracy: 1, "\(code)-texts-min")
            XCTAssertEqual(window.contentView?.bounds.height ?? 0, minSize.height, accuracy: 1, "\(code)-texts-min")

            // 4. Empty match while filtered offers Show all.
            shelf.query = "zzznomatch"
            XCTAssertTrue(shelf.visibleRows.isEmpty, code)
            XCTAssertNil(shelf.selected, code)
            host.layoutSubtreeIfNeeded()

            try await checkBarPreview("shelf-\(code)-filtered-empty", in: window, to: previews, [
                inside("no matches", tr("notes.empty.no_matches"), window),
                inside("show all", tr("notes.empty.show_all"), window),
            ]) { window.uiDebugSnapshot(to: $0) }

            // 5. Saving a caption on Entry 1 (same save path as NoteEditor) switches Add caption to Edit caption.
            shelf.query = ""
            shelf.filter = .images
            var updatedImage1 = image1
            let addedCaption = lang == .polish ? "Kadr otwierający odcinek" : "Opening frame for episode"
            updatedImage1.caption = addedCaption
            try await shelf.save(updatedImage1)
            XCTAssertEqual(shelf.filter, .images, code)
            XCTAssertEqual(shelf.selected?.id, image1.id, code)
            host.layoutSubtreeIfNeeded()

            try await checkBarPreview("shelf-\(code)-caption-added", in: window, to: previews, [
                shelfSidebarRow(badge: badgeImage1, title: addedCaption, source: "T3 Code", in: window),
                inside("detail position", badgeImage1, window),
                inside("detail image", tr("notes.detail.image_a11y"), window),
                visibleSelectableCaption(addedCaption, in: window),
                inside("edit caption", editCaption, window),
                shelfButtonCount(editCaption, equals: 1),
                shelfButtonCount(addCaption, equals: 0),
                inside("to T3", tr("notes.detail.to_t3"), window),
            ]) { window.uiDebugSnapshot(to: $0) }

            // No implicit copying, no T3 side effects, no UserDefaults persistence in profile.
            XCTAssertEqual(board.string(forType: .string), "Zachowaj", "\(code): no implicit clipboard write")
            XCTAssertNil(shelf.copiedID, "\(code): reading and filtering copy nothing")
            XCTAssertEqual(t3Invocations, 0, "\(code): Do T3 never fires implicitly")
            XCTAssertNil(defaults.persistentDomain(forName: suiteName), "\(code): no settings written")
        }
    }
}
