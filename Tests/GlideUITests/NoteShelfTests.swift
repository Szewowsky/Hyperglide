import AppKit
import SwiftUI
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

@MainActor
final class NoteShelfTests: XCTestCase {
    private var root: URL!
    private var archive: NoteArchive!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("glide-notes-\(UUID().uuidString)")
        archive = NoteArchive(root: root)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testNotesPreserveWordsAndOnlyCaptureAnExplicitSource() {
        let cases: [(String, NoteCommand)] = [
            ("Zapisz to.", .save(.screen, "")),
            ("Zapisz to z notatką: Świetny dół, nie zmieniaj!", .save(.screen, "Świetny dół, nie zmieniaj!")),
            ("zapisz ekran: zerknij na 6.3", .save(.screen, "zerknij na 6.3")),
            ("Zapisz ZAZNACZENIE z opisem cytat do intro", .save(.selection, "cytat do intro")),
            ("Zapisz schowek: źródło", .save(.clipboard, "źródło")),
            ("Zapisz na polce: Wróć do tego, nie wysyłaj.", .save(.text, "Wróć do tego, nie wysyłaj.")),
            ("Zapisz na półce — Zapisz to!", .save(.text, "Zapisz to!")),
            ("Pokaż półkę", .show), ("Skopiuj ostatni wpis z półki", .copyLatest),
            ("Pokaż półkę Hyperglide.", .show), ("otworz polke", .show),
            ("Zapisz na półce. Otwórz Notatki Apple.", .save(.text, "Otwórz Notatki Apple.")),
            ("Proszę, zapisz na półce nie wysyłaj tego!", .save(.text, "nie wysyłaj tego!")),
            ("Zapisz ekran na półce", .save(.screen, "")),
            ("Zapisz ekran na półce z opisem: Świetny montaż!", .save(.screen, "Świetny montaż!")),
            ("Zapisz zaznaczenie na półce", .save(.selection, "")),
            ("Zapisz schowek na półce", .save(.clipboard, ""))
        ]
        for (text, command) in cases {
            XCTAssertEqual(LocalCommand.recognize(text), .glide(.note(command)), text)
        }
        for other in ["nie zapisuj tego", "Napisz „zapisz to”", "„Zapisz to”", "Zapisz to jako PDF",
                      "Zapisz to w Pages", "Zapisz ekran i prześlij", "Nie, zapisz to"] {
            XCTAssertNil(LocalCommand.recognize(other), other)
        }
        XCTAssertEqual(LocalCommand.recognize("Wpisz w T3 Code: zapisz to"), .glide(.draftT3("zapisz to")))
    }

    func testShelfTextReachesOnlyTheLocalArchiveOnce() async throws {
        let shelf = NoteShelf(archive: archive, offscreen: true) { kind in
            XCTAssertEqual(kind, .text)
            return .init()
        }
        let text = "Zapisz na półce: Kup kawę. Nie otwieraj Notatek Apple!"
        guard case .glide(.note(let command)) = LocalCommand.recognize(text) else {
            return XCTFail("Expected a local shelf action")
        }
        let message = try await shelf.perform(command)
        XCTAssertEqual(message, L10n.tr("notes.feedback.saved"))
        let entries = try await archive.list()
        XCTAssertEqual(entries.map(\.caption), ["Kup kawę. Nie otwieraj Notatek Apple!"])
        XCTAssertEqual(entries.map(\.kind), [.text])
    }

    func testRestartSearchEditAndImagePreservation() async throws {
        let bytes = Data([1, 2, 3])
        let old = ClipNote(created: .distantPast, kind: .text, source: "T3 Code", caption: "Pierwsza")
        var new = ClipNote(kind: .screen, source: "Ego", caption: "Żółty mikrofon", hasImage: true)
        try await archive.save(old)
        try await archive.save(new, image: bytes)
        let second = NoteArchive(root: root)
        let saved = try await second.list()
        XCTAssertEqual(saved, [new, old])
        XCTAssertTrue(new.matches("żółty"))
        XCTAssertTrue(new.matches("EGO"))
        XCTAssertFalse(new.matches("T3"))
        new.caption = "Zmieniony opis"
        try await second.save(new)
        let reloaded = try await archive.list()
        XCTAssertEqual(reloaded.first, new)
        let jpg = try await archive.image(for: new.id)
        XCTAssertEqual(jpg, bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
    }

    func testCopyScreenDoesNotSubstituteTextOrChangeClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Zachowaj", forType: .string)
        let shelf = NoteShelf(archive: archive, offscreen: true, pasteboard: board) { _ in XCTFail(); return .init() }
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Nie kopiuj"))
        guard case .glide(.note(let command)) = LocalCommand.recognize("Skopiuj ostatni screen z półki") else {
            return XCTFail("Expected a typed local copy")
        }
        do { _ = try await shelf.perform(command); XCTFail() } catch NoteError.noImages {}
        XCTAssertEqual(board.string(forType: .string), "Zachowaj")
        XCTAssertNil(shelf.copiedID)
    }

    func testBadInputsNeverCreatePartialEntries() async throws {
        let incomplete = ClipNote(kind: .screen, source: "", caption: "brak", hasImage: true)
        do { try await archive.save(incomplete); XCTFail() } catch NoteError.missingImage {}
        let large = ClipNote(kind: .text, source: "", caption: String(repeating: "ę", count: 128_001))
        do { try await archive.save(large); XCTFail() } catch NoteError.tooLarge {}
        let list = try await archive.list()
        XCTAssertTrue(list.isEmpty)
    }

    func testExplicitSaveIsLocalAndCanBeCopiedFromAnotherInstance() async throws {
        var requests: [ClipNote.Kind] = []
        let shelf = NoteShelf(archive: archive) { kind in
            requests.append(kind)
            return .init(quote: "Tekst z aplikacji")
        }
        _ = try await shelf.perform(.save(.selection, "Na później"))
        try await shelf.reload()
        let note = try XCTUnwrap(shelf.selected)
        XCTAssertEqual(note.quote, "Tekst z aplikacji")
        XCTAssertTrue(note.matches("aplikacji"))
        XCTAssertEqual(requests, [.selection])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try await shelf.copy(note, to: board)
        XCTAssertEqual(board.string(forType: .string), note.quote)
        XCTAssertEqual(requests, [.selection])
    }

    func testPrivateOrTemporaryClipboardIsNeverReadAsANote() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"] {
            board.clearContents()
            board.setString("dummy", forType: .string)
            board.setData(Data(), forType: .init(type))
            do { _ = try await NoteCapture.clipboard(board); XCTFail() } catch NoteError.restricted {}
        }
        board.clearContents()
        board.setString("  Światło  ", forType: .string)
        let content = try await NoteCapture.clipboard(board)
        XCTAssertEqual(content.quote, "Światło")
        XCTAssertNil(content.jpeg)
    }

    func testClipboardImageAndFailedCopyPreservesOriginal() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let note = ClipNote(kind: .clipboard, source: "", caption: "", hasImage: true)
        board.setString("Zachowaj", forType: .string)
        XCTAssertThrowsError(try NoteCapture.copy(note, image: nil, to: board))
        XCTAssertEqual(board.string(forType: .string), "Zachowaj")
        let img = NSImage(size: .init(width: 72, height: 48), flipped: false) { rect in
            NSColor.systemOrange.setFill()
            rect.fill()
            return true
        }
        board.clearContents()
        board.setData(try XCTUnwrap(img.tiffRepresentation), forType: .tiff)
        let contents = try await NoteCapture.clipboard(board)
        let jpeg = try XCTUnwrap(contents.jpeg)
        XCTAssertTrue(jpeg.starts(with: [0xff, 0xd8]))
        try NoteCapture.copy(note, image: jpeg, to: board)
        XCTAssertNotNil(NSImage(pasteboard: board))
    }

    func testRevokingScreenshotsWhileApprovingPreventsSavingCapturedData() async throws {
        var allowed = true
        let shelf = NoteShelf(archive: archive, offscreen: true, allowsScreenSave: { allowed }) { _ in
            .init(jpeg: Data([1, 2, 3]))
        }
        do {
            _ = try await shelf.perform(.save(.screen, "Próba")) { _ in allowed = false }
            XCTFail("Policy was revoked")
        } catch NoteError.disabled {}
        let entries = try await archive.list()
        XCTAssertTrue(entries.isEmpty)
    }

    func testNeverScreenshotsIsARealBlocker() async throws {
        let domain = "glide.notes.test-\(UUID().uuidString)"
        defer { InMemoryDefaults().removePersistentDomain(forName: domain) }
        let settings = AppSettings(defaults: InMemoryDefaults(suiteName: domain)!)
        settings.screenshotPolicy = .never
        do { _ = try await NoteCapture.read(.screen, settings: settings); XCTFail() } catch NoteError.disabled {}
        let text = try await NoteCapture.read(.text, settings: settings)
        XCTAssertNil(text.jpeg)
        XCTAssertTrue(text.quote.isEmpty)
    }

    func testScreenshotStreamIsDisabledAtLaunchAndOutsideActiveTasks() {
        let capture = PerceptionScreenCapture(rules: ScreenshotRules(settings: AppSettings(defaults: InMemoryDefaults())))
        XCTAssertFalse(capture.isEnabled)
        for phase in [AgentPhase.starting, .thinking, .acting] {
            capture.updateStreaming(phase: phase, policy: .auto)
            XCTAssertTrue(capture.isEnabled)
            capture.updateStreaming(phase: phase, policy: .never)
            XCTAssertFalse(capture.isEnabled)
        }
        for phase in [AgentPhase.confirming, .paused, .idle, .error("test")] {
            capture.updateStreaming(phase: .acting, policy: .always)
            capture.updateStreaming(phase: phase, policy: .always)
            XCTAssertFalse(capture.isEnabled)
        }
    }

    func testOffscreenNotesAndSearch() async throws {
        let shelf = NoteShelf(archive: archive) { _ in XCTFail("No capture"); return .init() }
        try await archive.save(ClipNote(kind: .text, source: "T3 Code", caption: "Pomysł na otwarcie odcinka"))
        try await archive.save(ClipNote(kind: .clipboard, source: "", caption: "Animacja słów", quote: "Glyph Mound Voice Input"))
        try await archive.save(ClipNote(kind: .selection, source: "Ego", caption: "Rytm montażu",
                                        quote: "Zostaw oddech po pytaniu. Pokaż efekt, zanim opowiesz, jak powstał."))
        try await shelf.reload()
        shelf.query = "T3"
        XCTAssertEqual(shelf.filtered.count, 1)
        XCTAssertEqual(shelf.selected?.kind, .text)
        shelf.query = ""
        let host = NSHostingView(rootView: NoteShelfView(shelf: shelf))
        host.sizingOptions = [.minSize]
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 526)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.contentView?.bounds.width, 800)
        XCTAssertEqual(window.contentView?.bounds.height, 526)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 5000)
        if let folder = ProcessInfo.processInfo.environment["GLIDE_COMPOSER_SNAPSHOTS"] {
            let url = URL(fileURLWithPath: folder, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try png.write(to: url.appendingPathComponent("notes.png"))
        }
    }

    func testNoteShelfCaptureConsentAppliesOnOpenLiveCloseReopenAndPresentationModeWithoutAutoOpening() async throws {
        let domain = "glide.notes.capture.test-\(UUID().uuidString)"
        defer { InMemoryDefaults().removePersistentDomain(forName: domain) }
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: domain))
        let mode = GlideStudioMode(defaults: defaults)
        let shelf = NoteShelf(archive: archive, studioMode: mode, offscreen: true) { _ in
            XCTFail("No capture")
            return .init()
        }
        defer { shelf.closeWindowForTesting() }

        XCTAssertFalse(mode.showNoteShelfInCapture)
        XCTAssertFalse(mode.showCommandBarInCapture)
        XCTAssertFalse(shelf.isWindowOpenForTesting)
        XCTAssertNil(shelf.windowSharingTypeForTesting)

        // Toggling capture consent while closed must never auto-open the NoteShelf window.
        mode.showNoteShelfInCapture = true
        XCTAssertFalse(shelf.isWindowOpenForTesting)
        XCTAssertNil(shelf.windowSharingTypeForTesting)
        mode.showNoteShelfInCapture = false

        // Opening starts with .none when consent is off.
        _ = try await shelf.perform(.show)
        XCTAssertTrue(shelf.isWindowOpenForTesting)
        XCTAssertEqual(shelf.windowSharingTypeForTesting, .some(NSWindow.SharingType.none))

        // Command-bar consent and presentation mode do not expose NoteShelf.
        mode.showCommandBarInCapture = true
        mode.isManual = true
        mode.isRecording = true
        XCTAssertEqual(shelf.windowSharingTypeForTesting, .some(NSWindow.SharingType.none))
        mode.showCommandBarInCapture = false
        mode.isManual = false
        mode.isRecording = false

        // Live toggle updates open window between .readOnly and .none.
        mode.showNoteShelfInCapture = true
        XCTAssertEqual(shelf.windowSharingTypeForTesting, .readOnly)
        mode.isManual = true
        mode.isRecording = true
        XCTAssertEqual(shelf.windowSharingTypeForTesting, .readOnly)
        mode.isManual = false
        mode.isRecording = false

        mode.showNoteShelfInCapture = false
        XCTAssertEqual(shelf.windowSharingTypeForTesting, .some(NSWindow.SharingType.none))
        mode.showNoteShelfInCapture = true
        XCTAssertEqual(shelf.windowSharingTypeForTesting, .readOnly)

        // Closing and reopening preserves session consent and starts as .readOnly on reopen.
        shelf.closeWindowForTesting()
        XCTAssertFalse(shelf.isWindowOpenForTesting)
        XCTAssertNil(shelf.windowSharingTypeForTesting)
        XCTAssertTrue(mode.showNoteShelfInCapture)

        _ = try await shelf.perform(.show)
        XCTAssertTrue(shelf.isWindowOpenForTesting)
        XCTAssertEqual(shelf.windowSharingTypeForTesting, .readOnly)

        // Toggling off and reopening applies .none from creation.
        mode.showNoteShelfInCapture = false
        XCTAssertEqual(shelf.windowSharingTypeForTesting, .some(NSWindow.SharingType.none))
        shelf.closeWindowForTesting()
        _ = try await shelf.perform(.show)
        XCTAssertEqual(shelf.windowSharingTypeForTesting, .some(NSWindow.SharingType.none))
        shelf.closeWindowForTesting()
    }

    func testNoteShelfCaptureConsentIsSessionOnlyAndSettingsToggleRendersInPolishAndEnglish() throws {
        addTeardownBlock { L10n.setSelection(.system) }
        let domain = "glide.notes.settings.test-\(UUID().uuidString)"
        defer { InMemoryDefaults().removePersistentDomain(forName: domain) }
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: domain))

        let mode = GlideStudioMode(defaults: defaults)
        XCTAssertNil(defaults.persistentDomain(forName: domain))
        mode.showNoteShelfInCapture = true
        XCTAssertNil(defaults.persistentDomain(forName: domain), "note shelf capture consent must not persist in UserDefaults")
        XCTAssertFalse(GlideStudioMode(defaults: defaults).showNoteShelfInCapture)

        XCTAssertEqual(SettingsBehaviorSectionView.recordingNotesFooterKey(allowCapture: false),
                       "settings.behavior.recording_notes_footer_off")
        XCTAssertEqual(SettingsBehaviorSectionView.recordingNotesFooterKey(allowCapture: true),
                       "settings.behavior.recording_notes_footer_on")

        for (lang, expectedToggle) in [
            (InterfaceLanguage.polish, "Pokaż Półkę Hyperglide w nagraniach i transmisjach"),
            (InterfaceLanguage.english, "Show Hyperglide Shelf in recordings & streams"),
        ] {
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            let loginItem = LoginItemController(service: InertLoginItemService())

            XCTAssertEqual(L10n.tr("settings.behavior.recording_notes_toggle"), expectedToggle)
            let offFooter = L10n.tr(SettingsBehaviorSectionView.recordingNotesFooterKey(allowCapture: false))
            let onFooter = L10n.tr(SettingsBehaviorSectionView.recordingNotesFooterKey(allowCapture: true))
            XCTAssertTrue(offFooter.localizedCaseInsensitiveContains("macOS"))
            XCTAssertNotEqual(offFooter, onFooter)

            for allowed in [false, true] {
                mode.showNoteShelfInCapture = allowed
                let host = NSHostingView(
                    rootView: SettingsBehaviorSectionView(settings: settings, loginItem: loginItem, studio: mode)
                        .environment(\.colorScheme, .dark)
                )
                host.frame = NSRect(x: 0, y: 0, width: 640, height: 640)
                host.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(host.fittingSize.width, 0)
                XCTAssertGreaterThan(host.fittingSize.height, 0)
            }
            XCTAssertTrue(mode.showNoteShelfInCapture)
        }
    }

    // MARK: - Cancellation (Stop or a mode change withdraws the right to act)

    func testLateCaptureAfterCancelNeverSavesANote() async throws {
        let gate = DeferredTestReply()
        let shelf = NoteShelf(archive: archive) { _ in
            await gate.wait()
            return .init(quote: "Tekst z aplikacji")
        }
        let task = Task { try await shelf.perform(.save(.selection, "Na później")) }
        let entered = await gate.untilEntered()
        XCTAssertTrue(entered, "the capture was never requested")
        task.cancel()
        gate.release()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let saved = try await archive.list()
        XCTAssertTrue(saved.isEmpty)
    }

    func testCancelledArchiveSaveWritesNothingButAManualSaveStillWorks() async throws {
        let note = ClipNote(kind: .text, source: "", caption: "Wróć do tego")
        let archive = self.archive!
        let cancelled = Task { try await archive.save(note) }
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let none = try await archive.list()
        XCTAssertTrue(none.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.directory(for: note.id).path))

        try await archive.save(note)
        let saved = try await archive.list()
        XCTAssertEqual(saved, [note])
    }

    func testCancelledShowOrCopyLatestNeitherOpensTheWindowNorCopies() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("Zachowaj", forType: .string)
        let shelf = NoteShelf(archive: archive, offscreen: true, pasteboard: board) { _ in
            XCTFail("No capture")
            return .init()
        }
        defer { shelf.closeWindowForTesting() }
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Ostatnia notatka"))

        for command in [NoteCommand.show, .copyLatest, .save(.text, "Nowa")] {
            let task = Task { try await shelf.perform(command) }
            task.cancel()
            do {
                _ = try await task.value
                XCTFail("Expected CancellationError for \(command)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(command): \(error)")
            }
        }
        XCTAssertFalse(shelf.isWindowOpenForTesting)
        XCTAssertNil(shelf.copiedID)
        XCTAssertEqual(board.string(forType: .string), "Zachowaj")
        let notes = try await archive.list()
        XCTAssertEqual(notes.map(\.caption), ["Ostatnia notatka"])

        // Without a cancel the same command copies to the injected pasteboard only.
        let message = try await shelf.perform(.copyLatest)
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(board.string(forType: .string), "Ostatnia notatka")
    }

    // MARK: - Preview 5: Mixed Archive, Filter Contract & Scoped Resolution

    private func syntheticJPEG(width: Int, height: Int, color: NSColor) throws -> Data {
        let img = NSImage(size: .init(width: width, height: height), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
        let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(img.tiffRepresentation)))
        return try XCTUnwrap(rep.representation(using: .jpeg, properties: [:]))
    }

    private func saveMixedArchive() async throws -> (a: ClipNote, b: ClipNote, c: ClipNote, d: ClipNote, jpegA: Data, jpegC: Data, jpegD: Data) {
        let jpegA = try syntheticJPEG(width: 40, height: 30, color: .systemBlue)
        let jpegC = try syntheticJPEG(width: 56, height: 36, color: .systemGreen)
        let jpegD = try syntheticJPEG(width: 68, height: 44, color: .systemRed)

        let a = ClipNote(created: Date(timeIntervalSince1970: 400), kind: .screen, source: "Safari", caption: "Opis A", hasImage: true)
        let b = ClipNote(created: Date(timeIntervalSince1970: 300), kind: .text, source: "Notes", caption: "Tekst B")
        let c = ClipNote(created: Date(timeIntervalSince1970: 200), kind: .screen, source: "Xcode", caption: "Opis C", hasImage: true)
        let d = ClipNote(created: Date(timeIntervalSince1970: 100), kind: .screen, source: "Finder", caption: "", quote: "Cytat D", hasImage: true)

        try await archive.save(d, image: jpegD)
        try await archive.save(c, image: jpegC)
        try await archive.save(b)
        try await archive.save(a, image: jpegA)
        return (a, b, c, d, jpegA, jpegC, jpegD)
    }

    func testMixedArchiveResolvesGlobalAndTypedPositionsWithoutSubstitution() async throws {
        let (a, b, c, d, _, _, _) = try await saveMixedArchive()

        // Global scope (.all)
        let global2 = try await archive.resolvedEntry(at: 2, content: .entry, scope: .all)
        XCTAssertEqual(global2, .init(position: 2, typePosition: 1, note: b))

        // "drugi wpis z opisem" counts globally (#2 is text B -> missingImage, never skips to C)
        do {
            _ = try await archive.resolvedEntry(at: 2, content: .imageWithCaption, scope: .all)
            XCTFail("Global #2 is a text entry and must not substitute an image")
        } catch { XCTAssertEqual(error as? NoteError, .missingImage) }

        // Global #4 is screen D without caption -> missingCaption (quote never substitutes caption)
        do {
            _ = try await archive.resolvedEntry(at: 4, content: .imageWithCaption, scope: .all)
            XCTFail("Image without caption must fail")
        } catch { XCTAssertEqual(error as? NoteError, .missingCaption) }

        // Image scope (.images)
        let img1 = try await archive.resolvedEntry(at: 1, content: .image, scope: .images)
        let img2 = try await archive.resolvedEntry(at: 2, content: .image, scope: .images)
        let img2Cap = try await archive.resolvedEntry(at: 2, content: .imageWithCaption, scope: .images)
        let img3 = try await archive.resolvedEntry(at: 3, content: .image, scope: .images)
        XCTAssertEqual(img1, .init(position: 1, typePosition: 1, note: a))
        XCTAssertEqual(img2, .init(position: 3, typePosition: 2, note: c))
        XCTAssertEqual(img2Cap, .init(position: 3, typePosition: 2, note: c))
        XCTAssertEqual(img3, .init(position: 4, typePosition: 3, note: d))

        // 3rd image has no caption -> missingCaption
        do {
            _ = try await archive.resolvedEntry(at: 3, content: .imageWithCaption, scope: .images)
            XCTFail("3rd image without caption must fail")
        } catch { XCTAssertEqual(error as? NoteError, .missingCaption) }

        // 4th image does not exist -> missingPosition
        do {
            _ = try await archive.resolvedEntry(at: 4, content: .image, scope: .images)
            XCTFail("Only 3 images exist")
        } catch { XCTAssertEqual(error as? NoteError, .missingPosition) }

        // Text scope (.texts)
        let txt1 = try await archive.resolvedEntry(at: 1, content: .text, scope: .texts)
        XCTAssertEqual(txt1, .init(position: 2, typePosition: 1, note: b))
        do {
            _ = try await archive.resolvedEntry(at: 2, content: .text, scope: .texts)
            XCTFail("Only 1 text exists")
        } catch { XCTAssertEqual(error as? NoteError, .missingPosition) }
    }

    func testSecondImageWithCaptionCountsSecondImageNotSecondCaptionedImage() async throws {
        let jpeg1 = try syntheticJPEG(width: 32, height: 24, color: .systemBlue)
        let jpeg2 = try syntheticJPEG(width: 48, height: 24, color: .systemRed)
        let jpeg3 = try syntheticJPEG(width: 64, height: 24, color: .systemGreen)
        let img1 = ClipNote(created: Date(timeIntervalSince1970: 300), kind: .screen, source: "", caption: "Opis 1", hasImage: true)
        let img2NoCap = ClipNote(created: Date(timeIntervalSince1970: 200), kind: .screen, source: "", caption: "   ", hasImage: true)
        let img3Cap = ClipNote(created: Date(timeIntervalSince1970: 100), kind: .screen, source: "", caption: "Opis 3", hasImage: true)
        try await archive.save(img3Cap, image: jpeg3)
        try await archive.save(img2NoCap, image: jpeg2)
        try await archive.save(img1, image: jpeg1)

        do {
            _ = try await archive.resolvedEntry(at: 2, content: .imageWithCaption, scope: .images)
            XCTFail("2nd image lacks caption and must not substitute 3rd captioned image")
        } catch {
            XCTAssertEqual(error as? NoteError, .missingCaption)
        }
    }

    func testShelfFilterVisibleRowsSelectedAndRevealOnCommand() async throws {
        let (a, b, c, d, _, _, _) = try await saveMixedArchive()
        let shelf = NoteShelf(archive: archive, offscreen: true) { _ in
            XCTFail("No capture")
            return .init()
        }
        defer { shelf.closeWindowForTesting() }
        _ = try await shelf.perform(.show)

        struct RowKey: Equatable { let position: Int; let typePosition: Int; let id: UUID }
        func rowKeys(_ shelf: NoteShelf) -> [RowKey] {
            shelf.visibleRows.map { RowKey(position: $0.position, typePosition: $0.typePosition, id: $0.note.id) }
        }

        XCTAssertEqual(shelf.filter, .all)
        XCTAssertEqual(rowKeys(shelf), [
            RowKey(position: 1, typePosition: 1, id: a.id),
            RowKey(position: 2, typePosition: 1, id: b.id),
            RowKey(position: 3, typePosition: 2, id: c.id),
            RowKey(position: 4, typePosition: 3, id: d.id)
        ])

        shelf.filter = .images
        XCTAssertEqual(rowKeys(shelf), [
            RowKey(position: 1, typePosition: 1, id: a.id),
            RowKey(position: 3, typePosition: 2, id: c.id),
            RowKey(position: 4, typePosition: 3, id: d.id)
        ])
        XCTAssertEqual(shelf.filtered.map(\.id), [a.id, c.id, d.id])
        XCTAssertEqual(shelf.selected?.id, a.id)

        // Query + filter keep pre-filter position and typePosition.
        shelf.query = "Opis C"
        XCTAssertEqual(rowKeys(shelf), [
            RowKey(position: 3, typePosition: 2, id: c.id)
        ])
        XCTAssertEqual(shelf.selected?.id, c.id)

        // Texts filter with conflicting query yields empty results and no selection.
        shelf.filter = .texts
        XCTAssertTrue(shelf.visibleRows.isEmpty)
        XCTAssertTrue(shelf.filtered.isEmpty)
        XCTAssertNil(shelf.selected)
        XCTAssertThrowsError(try shelf.draftPosition(nil))

        // Clearing query under .texts shows text B with global position 2, typePosition 1.
        shelf.query = ""
        XCTAssertEqual(rowKeys(shelf), [
            RowKey(position: 2, typePosition: 1, id: b.id)
        ])
        XCTAssertEqual(shelf.selected?.id, b.id)

        // .select command resets filter/query and reveals the requested entry.
        shelf.filter = .images
        shelf.query = "nie istnieje"
        _ = try await shelf.perform(.select(1, content: .text, scope: .texts))
        XCTAssertEqual(shelf.filter, .all)
        XCTAssertEqual(shelf.query, "")
        XCTAssertEqual(shelf.selected?.id, b.id)
        XCTAssertTrue(shelf.isWindowOpenForTesting)

        // .select with .imageWithCaption reveals screen C (global 3, image 2) and refuses uncaptioned D.
        shelf.filter = .texts
        shelf.query = "B"
        _ = try await shelf.perform(.select(2, content: .imageWithCaption, scope: .images))
        XCTAssertEqual(shelf.filter, .all)
        XCTAssertEqual(shelf.query, "")
        XCTAssertEqual(shelf.selected?.id, c.id)

        do {
            _ = try await shelf.perform(.select(3, content: .imageWithCaption, scope: .images))
            XCTFail("Screen D has no caption")
        } catch { XCTAssertEqual(error as? NoteError, .missingCaption) }
        XCTAssertEqual(shelf.selected?.id, c.id)

        // Closing window resets filter back to .all.
        shelf.filter = .images
        shelf.closeWindowForTesting()
        XCTAssertEqual(shelf.filter, .all)
    }

    func testCopyWithApprovalShowsGlobalAndTypePositionsWhenDifferent() async throws {
        let (_, b, c, _, _, jpegC, _) = try await saveMixedArchive()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("Poprzedni", forType: .string)
        let shelf = NoteShelf(archive: archive, offscreen: true, pasteboard: board) { _ in XCTFail(); return .init() }
        defer { shelf.closeWindowForTesting() }

        usePolishInterface()
        var questions: [String] = []
        let msgImage = try await shelf.perform(.copyEntry(2, content: .image, scope: .images)) { q in
            questions.append(q)
        }
        XCTAssertEqual(msgImage, L10n.tr("notes.feedback.copied_entry"))
        XCTAssertTrue(questions.last?.contains("3") == true && questions.last?.contains("2") == true, "\(questions)")
        XCTAssertEqual(shelf.copiedID, c.id)
        XCTAssertNotNil(NSImage(pasteboard: board))

        let msgText = try await shelf.perform(.copyEntry(1, content: .text, scope: .texts)) { q in
            questions.append(q)
        }
        XCTAssertEqual(msgText, L10n.tr("notes.feedback.copied_entry"))
        XCTAssertTrue(questions.last?.contains("2") == true && questions.last?.contains("1") == true, "\(questions)")
        XCTAssertEqual(board.string(forType: .string), b.caption)
        XCTAssertEqual(shelf.copiedID, b.id)

        // Check expected image bytes are readable from archive.
        let stored = try await archive.image(for: c.id)
        XCTAssertEqual(stored, jpegC)
    }

    // MARK: - Open Shelf vs. changed archive (explicit numbers never pick other data)

    /// Removes a note's folder directly (no Trash), as another instance or Finder could while the Shelf is open.
    private func removeOnDisk(_ note: ClipNote) throws {
        try FileManager.default.removeItem(at: archive.directory(for: note.id))
    }

    func testIdenticalDatesListInAFixedOrderAndAPickAmongThemIsStillRefused() async throws {
        let date = Date(timeIntervalSince1970: 500)
        let ids = [UUID(), UUID(), UUID()]
        for (index, id) in ids.enumerated() {
            try await archive.save(ClipNote(id: id, created: date, kind: .text, source: "", caption: "Ten sam czas \(index)"))
        }
        let first = try await archive.list()
        let second = try await NoteArchive(root: root).list()
        XCTAssertEqual(first.map(\.id), ids.sorted { $0.uuidString < $1.uuidString })
        XCTAssertEqual(second, first)
        for position in 1...3 {
            do {
                _ = try await archive.resolvedEntry(at: position)
                XCTFail("Entries with the same date are ambiguous")
            } catch { XCTAssertEqual(error as? NoteError, .unreadable) }
        }
    }

    func testOpenShelfRefusesNumberedCopyAndSelectWhenTheArchiveChangedAfterLoading() async throws {
        let jpeg = try syntheticJPEG(width: 24, height: 16, color: .systemTeal)
        let text = ClipNote(created: Date(timeIntervalSince1970: 300), kind: .text, source: "", caption: "Tekst")
        let first = ClipNote(created: Date(timeIntervalSince1970: 200), kind: .screen, source: "", caption: "Screen 1", hasImage: true)
        let second = ClipNote(created: Date(timeIntervalSince1970: 100), kind: .screen, source: "", caption: "Screen 2", hasImage: true)
        try await archive.save(second, image: jpeg)
        try await archive.save(first, image: jpeg)
        try await archive.save(text)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("Zachowaj", forType: .string)
        let shelf = NoteShelf(archive: archive, offscreen: true, pasteboard: board) { _ in XCTFail(); return .init() }
        defer { shelf.closeWindowForTesting() }
        _ = try await shelf.perform(.show)
        let shown = shelf.notes
        let selectedBefore = shelf.selectedID
        XCTAssertEqual(shown.map(\.id), [text.id, first.id, second.id])

        // On disk the text is replaced by a newer screen: [Nowy, Screen 1, Screen 2]. The open list still
        // shows Screen 1 as entry 2 / screen 1 and Screen 2 as screen 2.
        try removeOnDisk(text)
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 300), kind: .screen, source: "",
                                        caption: "Nowy", hasImage: true), image: jpeg)

        // Same global number and same note, different per-kind number: refused, not copied.
        let commands: [NoteCommand] = [
            .copyEntry(2, content: .entry, scope: .all),
            .copyEntry(2, content: .image, scope: .images),
            .copyLatest,
            .select(2, content: .image, scope: .images),
            .select(1, content: .entry, scope: .all)
        ]
        for command in commands {
            do {
                _ = try await shelf.perform(command)
                XCTFail("Stale open Shelf must refuse \(command)")
            } catch { XCTAssertEqual(error as? NoteError, .unreadable, "\(command)") }
        }
        // The same refusal with an approval: no question is asked for a number that no longer matches.
        var questions: [String] = []
        do {
            _ = try await shelf.perform(.copyEntry(2, content: .image, scope: .images)) { questions.append($0) }
            XCTFail("Stale open Shelf must refuse before approval")
        } catch { XCTAssertEqual(error as? NoteError, .unreadable) }
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(board.string(forType: .string), "Zachowaj")
        XCTAssertNil(shelf.copiedID)
        XCTAssertEqual(shelf.notes, shown)
        XCTAssertEqual(shelf.selectedID, selectedBefore)

        // "Pokaż półkę" reads the archive again; the same numbers then name what the list shows.
        _ = try await shelf.perform(.show)
        let message = try await shelf.perform(.copyEntry(2, content: .image, scope: .images))
        XCTAssertEqual(message, L10n.tr("notes.feedback.copied_entry"))
        XCTAssertEqual(shelf.copiedID, first.id)
    }

    func testHiddenOpenShelfKeepsItsNumbersAndClosingRestoresTheLatestContract() async throws {
        let older = ClipNote(created: Date(timeIntervalSince1970: 100), kind: .text, source: "", caption: "Starszy")
        let newer = ClipNote(created: Date(timeIntervalSince1970: 200), kind: .text, source: "", caption: "Nowszy")
        try await archive.save(older)
        try await archive.save(newer)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let shelf = NoteShelf(archive: archive, offscreen: true, pasteboard: board) { _ in XCTFail(); return .init() }
        defer { shelf.closeWindowForTesting() }
        _ = try await shelf.perform(.select(2))
        XCTAssertEqual(shelf.selectedID, older.id)

        // Hidden, minimized or moved to another display: the window stays open, so do its numbers.
        shelf.orderOutWindowForTesting()
        XCTAssertTrue(shelf.isWindowOpenForTesting)
        XCTAssertEqual(try shelf.draftPosition(nil), 2)
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 300), kind: .text, source: "", caption: "Najnowszy"))
        do {
            _ = try await shelf.perform(.copyEntry(2))
            XCTFail("A hidden but open Shelf still shows the old numbers")
        } catch { XCTAssertEqual(error as? NoteError, .unreadable) }
        XCTAssertNil(shelf.copiedID)

        // Without a number: the open Shelf uses its selection, and refuses precisely when there is none.
        shelf.selectedID = nil
        do { _ = try shelf.draftPosition(nil); XCTFail() } catch { XCTAssertEqual(error as? NoteError, .noSelectedEntry) }

        // Closed: no numbers on screen, the archive decides and "latest" is the newest entry.
        shelf.closeWindowForTesting()
        XCTAssertEqual(try shelf.draftPosition(nil), 1)
        _ = try await shelf.perform(.copyEntry(2))
        XCTAssertEqual(board.string(forType: .string), newer.caption)
        _ = try await shelf.perform(.copyLatest)
        XCTAssertEqual(board.string(forType: .string), "Najnowszy")
    }

    func testMissingKindAndBadNumberMessagesSayWhatIsMissing() async throws {
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Sam tekst"))
        do {
            _ = try await archive.resolvedEntry(at: 1, content: .image, scope: .images)
            XCTFail()
        } catch { XCTAssertEqual(error as? NoteError, .noImages) }
        do {
            _ = try await archive.resolvedEntry(at: 2, content: .text, scope: .texts)
            XCTFail()
        } catch { XCTAssertEqual(error as? NoteError, .missingPosition) }

        let other = NoteArchive(root: root.appendingPathComponent("images-only"))
        try await other.save(ClipNote(kind: .screen, source: "", caption: "", hasImage: true),
                             image: syntheticJPEG(width: 8, height: 8, color: .systemPink))
        do {
            _ = try await other.resolvedEntry(at: 1, content: .text, scope: .texts)
            XCTFail()
        } catch { XCTAssertEqual(error as? NoteError, .noTexts) }

        let messages = [NoteError.noImages, .noTexts, .noSelectedEntry, .missingImage, .textOnly, .missingPosition]
            .map { $0.errorDescription ?? "" }
        XCTAssertFalse(messages.contains(where: \.isEmpty))
        XCTAssertEqual(Set(messages).count, messages.count)
    }
}
