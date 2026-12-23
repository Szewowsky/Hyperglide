import AppKit
import ApplicationServices
import GlideCore
import XCTest
@testable import Glide

@MainActor
final class GlideVoiceCommandT3ActionTests: XCTestCase {

    override func setUp() async throws {
        usePolishInterface()
    }

    private func syntheticJPEG(width: Int = 72, height: Int = 48, color: NSColor = .systemOrange) throws -> Data {
        let image = NSImage(size: .init(width: width, height: height), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        return try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
    }

    func testImageWithCaptionAttachesExactPNGAndExactCaptionAfterThumbnailConfirmed() async throws {
        let archive = makeShelf()
        let firstCaption = "  Opis nr 2: „sprawdź 6.3”, nie wysyłaj!\nDruga linia.  "
        let firstJPEG = try syntheticJPEG(width: 96, height: 64, color: .systemBlue)
        let secondJPEG = try syntheticJPEG(width: 60, height: 40, color: .systemGreen)
        let older = ClipNote(
            created: Date(timeIntervalSince1970: 100),
            kind: .screen,
            source: "Safari",
            caption: firstCaption,
            quote: "Cytat nie jest opisem",
            hasImage: true
        )
        let newer = ClipNote(
            created: Date(timeIntervalSince1970: 200),
            kind: .screen,
            source: "Xcode",
            caption: "Inny opis najnowszego screena",
            hasImage: true
        )
        try await archive.save(older, image: firstJPEG)
        try await archive.save(newer, image: secondJPEG)

        let env = MockT3VoiceEnvironment()
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
        let answer = try await T3VoiceAction.shelfDraft(
            from: archive,
            newThread: true,
            position: 2,
            content: .imageWithCaption,
            environment: env
        )

        XCTAssertEqual(answer, "Obraz i opis z półki są w szkicu T3. Niczego nie wysłano.")
        XCTAssertEqual(env.shelfEvents, ["open", "newDraft", "inspect", "inspect", "image", "inspect", "inspect", "caption"])
        XCTAssertEqual(env.imageWrites.count, 1)
        XCTAssertEqual(env.imageWrites.first?.id, "fresh")
        let writtenPNG = try XCTUnwrap(env.imageWrites.first?.png)
        XCTAssertTrue(writtenPNG.starts(with: [137, 80, 78, 71]))
        let writtenBitmap = try XCTUnwrap(NSBitmapImageRep(data: writtenPNG))
        XCTAssertEqual(writtenBitmap.pixelsWide, NSBitmapImageRep(data: firstJPEG)?.pixelsWide)
        XCTAssertEqual(writtenBitmap.pixelsHigh, NSBitmapImageRep(data: firstJPEG)?.pixelsHigh)
        XCTAssertNotEqual(writtenBitmap.pixelsWide, NSBitmapImageRep(data: secondJPEG)?.pixelsWide)

        XCTAssertEqual(env.captionWrites.count, 1)
        XCTAssertEqual(env.captionWrites.first?.id, "fresh")
        XCTAssertEqual(env.captionWrites.first?.caption, firstCaption)
        XCTAssertNotEqual(env.captionWrites.first?.caption, older.quote)
        XCTAssertNotEqual(env.captionWrites.first?.caption, newer.caption)
        XCTAssertTrue(env.shelfWrites.isEmpty && env.pastedDrafts.isEmpty && env.copiedToClipboard.isEmpty)
    }

    func testImageWithCaptionUsesDistinctExistingThreadWhenNewThreadIsFalse() async throws {
        let archive = makeShelf()
        let firstJPEG = try syntheticJPEG(width: 84, height: 52, color: .systemTeal)
        let secondJPEG = try syntheticJPEG(width: 48, height: 32, color: .systemRed)
        try await archive.save(
            ClipNote(created: Date(timeIntervalSince1970: 100), kind: .screen, source: "", caption: "Opis starszego", hasImage: true),
            image: secondJPEG
        )
        try await archive.save(
            ClipNote(created: Date(timeIntervalSince1970: 200), kind: .screen, source: "", caption: "Opis najnowszego", hasImage: true),
            image: firstJPEG
        )

        let env = MockT3VoiceEnvironment()
        env.focusedField = .init(role: "AXTextArea", placeholder: "Zapytaj o cokolwiek", isValueSettable: true, characterCount: 0)
        env.currentDocumentID = "app://t3/#/thread/current"
        let answer = try await T3VoiceAction.shelfDraft(
            from: archive,
            newThread: false,
            position: 1,
            content: .imageWithCaption,
            environment: env
        )

        XCTAssertEqual(answer, "Obraz i opis z półki są w szkicu T3. Niczego nie wysłano.")
        XCTAssertEqual(env.newDraftCalls, 0)
        XCTAssertEqual(env.imageWrites.count, 1)
        XCTAssertNil(env.imageWrites.first?.id)
        XCTAssertEqual(NSBitmapImageRep(data: try XCTUnwrap(env.imageWrites.first?.png))?.pixelsWide,
                       NSBitmapImageRep(data: firstJPEG)?.pixelsWide)
        XCTAssertEqual(env.captionWrites.count, 1)
        XCTAssertNil(env.captionWrites.first?.id)
        XCTAssertEqual(env.captionWrites.first?.caption, "Opis najnowszego")
        XCTAssertTrue(env.copiedToClipboard.isEmpty && env.pastedDrafts.isEmpty)
    }

    func testImageOnlyAndEntryModesNeverAttachCaptionEvenWhenCaptionExists() async throws {
        let archive = makeShelf()
        try await archive.save(
            ClipNote(kind: .screen, source: "", caption: "Nie wolno tego wkleić automatycznie", hasImage: true),
            image: try syntheticJPEG()
        )
        let env = MockT3VoiceEnvironment()
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)

        for mode in [NoteCommand.Content.entry, .image] {
            let answer = try await T3VoiceAction.shelfDraft(
                from: archive,
                newThread: false,
                content: mode,
                environment: env
            )
            XCTAssertEqual(answer, "Obraz jest w szkicu T3. Niczego nie wysłano.")
        }
        XCTAssertEqual(env.imageWrites.count, 2)
        XCTAssertTrue(env.captionWrites.isEmpty && env.shelfWrites.isEmpty && env.copiedToClipboard.isEmpty)
    }

    func testImageWithCaptionRefusesMissingCaptionOrImageBeforeActivation() async throws {
        let archive = makeShelf()
        let env = MockT3VoiceEnvironment()

        func expectRefused<E: Error & Equatable>(_ expected: E, position: Int = 1, expectedNote: NoteArchive.ResolvedEntry? = nil) async {
            do {
                _ = try await T3VoiceAction.shelfDraft(
                    from: archive,
                    newThread: true,
                    position: position,
                    expected: expectedNote,
                    content: .imageWithCaption,
                    environment: env
                )
                XCTFail("Expected \(expected)")
            } catch {
                XCTAssertEqual(error as? E, expected)
            }
        }

        // Empty shelf
        await expectRefused(NoteError.noNote)

        // Text-only entry with caption
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 10), kind: .text, source: "", caption: "Sam tekst"))
        await expectRefused(NoteError.missingImage)

        // Image with empty caption (quote must never substitute for caption)
        try await archive.save(
            ClipNote(created: Date(timeIntervalSince1970: 20), kind: .screen, source: "", caption: "", quote: "Tylko cytat", hasImage: true),
            image: try syntheticJPEG()
        )
        await expectRefused(NoteError.missingCaption)

        // Image with whitespace-only caption
        try await archive.save(
            ClipNote(created: Date(timeIntervalSince1970: 30), kind: .screen, source: "", caption: "   \n\t ", quote: "Cytat", hasImage: true),
            image: try syntheticJPEG()
        )
        await expectRefused(NoteError.missingCaption)

        // Image with valid caption but corrupt image bytes
        try await archive.save(
            ClipNote(created: Date(timeIntervalSince1970: 40), kind: .screen, source: "", caption: "Dobry opis", hasImage: true),
            image: Data([1, 2, 3])
        )
        await expectRefused(NoteError.missingImage)

        // Stale expected entry and missing position
        let stale = try await archive.resolvedEntry(at: 4)
        await expectRefused(NoteError.unreadable, position: 1, expectedNote: stale)
        await expectRefused(NoteError.missingPosition, position: 99)

        XCTAssertEqual(env.openCalls, 0)
        XCTAssertTrue(env.imageWrites.isEmpty && env.captionWrites.isEmpty && env.copiedToClipboard.isEmpty)
    }

    func testImageWithCaptionRefusesOccupiedFieldOrExistingAttachmentsBeforePasting() async throws {
        let archive = makeShelf()
        try await archive.save(
            ClipNote(kind: .screen, source: "", caption: "Opis ekranu", hasImage: true),
            image: try syntheticJPEG()
        )
        let cases: [(T3FocusedFieldMetadata, Int?)] = [
            (.init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 4), 0),
            (.init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0), 1),
            (.init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0), 2),
            (.init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0), nil),
            (.init(role: "AXTextArea", placeholder: "Terminal prompt", isValueSettable: true, characterCount: 0), 0),
            (.init(role: "AXTextField", subrole: kAXSecureTextFieldSubrole as String, placeholder: "Ask", isValueSettable: true, characterCount: 0), 0),
            (.init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: false, characterCount: 0), 0),
        ]

        for (field, count) in cases {
            let env = MockT3VoiceEnvironment()
            env.focusedField = field
            env.initialAttachmentCount = count
            do {
                _ = try await T3VoiceAction.shelfDraft(
                    from: archive,
                    newThread: false,
                    content: .imageWithCaption,
                    environment: env
                )
                XCTFail("Expected refusal for \(field) with attachmentCount=\(String(describing: count))")
            } catch {
                XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable)
            }
            XCTAssertTrue(env.imageWrites.isEmpty && env.captionWrites.isEmpty && env.copiedToClipboard.isEmpty)
        }
    }

    func testImageWithCaptionRejectsMoreThanOneAttachmentAndUnverifiedImageWithoutRetry() async throws {
        let archive = makeShelf()
        try await archive.save(
            ClipNote(kind: .screen, source: "", caption: "Opis", hasImage: true),
            image: try syntheticJPEG()
        )

        // insertShelfImage reports unverified (e.g. live env saw 0 or 2 attachments)
        let unverifiedEnv = MockT3VoiceEnvironment()
        unverifiedEnv.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
        unverifiedEnv.writeOK = false
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: true, content: .imageWithCaption, environment: unverifiedEnv)
            XCTFail("Expected attachmentUnverified")
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .attachmentUnverified)
        }
        XCTAssertEqual(unverifiedEnv.imageWrites.count, 1)
        XCTAssertTrue(unverifiedEnv.captionWrites.isEmpty && unverifiedEnv.copiedToClipboard.isEmpty)

        // Post-image re-inspection sees 2 attachments (> 1) for .imageWithCaption
        let twoForCaption = MockT3VoiceEnvironment()
        twoForCaption.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
        twoForCaption.afterImageAttachmentCount = 2
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: true, content: .imageWithCaption, environment: twoForCaption)
            XCTFail("Expected imageAttachedCaptionSkipped when attachment count > 1")
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .imageAttachedCaptionSkipped)
        }
        XCTAssertEqual(twoForCaption.imageWrites.count, 1)
        XCTAssertTrue(twoForCaption.captionWrites.isEmpty && twoForCaption.copiedToClipboard.isEmpty)

        // Post-image re-inspection sees 2 attachments (> 1) for image-only
        let twoForImageOnly = MockT3VoiceEnvironment()
        twoForImageOnly.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
        twoForImageOnly.afterImageAttachmentCount = 2
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, content: .image, environment: twoForImageOnly)
            XCTFail("Expected attachmentUnverified when attachment count > 1")
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .attachmentUnverified)
        }
        XCTAssertEqual(twoForImageOnly.imageWrites.count, 1)
        XCTAssertTrue(twoForImageOnly.captionWrites.isEmpty)
    }

    func testExistingThreadDetectsRecipientChangeBeforeAndAfterImage() async throws {
        let archive = makeShelf()
        try await archive.save(
            ClipNote(kind: .screen, source: "", caption: "Opis wątku", hasImage: true),
            image: try syntheticJPEG()
        )

        // Change document URL between first and second inspect (newThread == false)
        let urlChanged = MockT3VoiceEnvironment()
        urlChanged.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
        urlChanged.currentDocumentID = "app://t3/#/thread/one"
        urlChanged.onInspect = { call in
            if call == 2 { urlChanged.currentDocumentID = "app://t3/#/thread/two" }
        }
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, content: .imageWithCaption, environment: urlChanged)
            XCTFail("Expected shelfFieldUnavailable")
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable)
        }
        XCTAssertTrue(urlChanged.imageWrites.isEmpty && urlChanged.captionWrites.isEmpty)

        // Change focused AX element between first and second inspect (newThread == false)
        let fieldChanged = MockT3VoiceEnvironment()
        fieldChanged.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
        fieldChanged.currentDocumentID = "app://t3/#/thread/one"
        fieldChanged.onInspect = { call in
            if call == 2 { fieldChanged.currentFieldID = "field-other" }
        }
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, content: .imageWithCaption, environment: fieldChanged)
            XCTFail("Expected shelfFieldUnavailable")
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable)
        }
        XCTAssertTrue(fieldChanged.imageWrites.isEmpty && fieldChanged.captionWrites.isEmpty)

        // Switch from existing thread to a draft between first and second inspect (newThread == false)
        let draftChanged = MockT3VoiceEnvironment()
        draftChanged.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
        draftChanged.currentDocumentID = "app://t3/#/thread/one"
        draftChanged.onInspect = { call in
            if call == 2 { draftChanged.currentDraftIDOverride = "unexpected" }
        }
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, content: .imageWithCaption, environment: draftChanged)
            XCTFail("Expected shelfFieldUnavailable")
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable)
        }
        XCTAssertTrue(draftChanged.imageWrites.isEmpty && draftChanged.captionWrites.isEmpty)
    }

    func testImageWithCaptionPartialFailuresReportClearlyInPolishAndEnglishWithoutRetry() async throws {
        let archive = makeShelf()
        let note = ClipNote(kind: .screen, source: "", caption: "Opis oryginalny", hasImage: true)
        try await archive.save(note, image: try syntheticJPEG())

        func makeEnv() -> MockT3VoiceEnvironment {
            let env = MockT3VoiceEnvironment()
            env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
            env.currentDocumentID = "app://t3/#/thread/one"
            return env
        }

        // Focus lost after image confirmed
        let focusLost = makeEnv()
        focusLost.onAfterImage = { focusLost.currentFieldID = "field-2" }
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, content: .imageWithCaption, environment: focusLost)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .imageAttachedCaptionSkipped)
        }
        XCTAssertEqual(focusLost.imageWrites.count, 1)
        XCTAssertTrue(focusLost.captionWrites.isEmpty)

        // Document changed after image confirmed (newThread == false)
        let docChanged = makeEnv()
        docChanged.onAfterImage = { docChanged.currentDocumentID = "app://t3/#/thread/two" }
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, content: .imageWithCaption, environment: docChanged)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .imageAttachedCaptionSkipped)
        }
        XCTAssertEqual(docChanged.imageWrites.count, 1)
        XCTAssertTrue(docChanged.captionWrites.isEmpty)

        // App lost frontmost after image confirmed
        let appChanged = makeEnv()
        appChanged.onAfterImage = { appChanged.isFrontmost = false }
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, content: .imageWithCaption, environment: appChanged)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .imageAttachedCaptionSkipped)
        }
        XCTAssertEqual(appChanged.imageWrites.count, 1)
        XCTAssertTrue(appChanged.captionWrites.isEmpty)

        // Shelf entry edited after image confirmed
        let entryChanged = makeEnv()
        entryChanged.onAfterImage = {
            var edited = note
            edited.caption = "Zmieniony opis"
            try? await archive.save(edited)
        }
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, content: .imageWithCaption, environment: entryChanged)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .imageAttachedCaptionSkipped)
        }
        XCTAssertEqual(entryChanged.imageWrites.count, 1)
        XCTAssertTrue(entryChanged.captionWrites.isEmpty)
        try await archive.save(note)

        // Caption insertion returns .targetChanged
        let targetChanged = makeEnv()
        targetChanged.captionResult = .targetChanged
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, content: .imageWithCaption, environment: targetChanged)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .imageAttachedCaptionSkipped)
        }
        XCTAssertEqual(targetChanged.imageWrites.count, 1)
        XCTAssertEqual(targetChanged.captionWrites.count, 1)

        // Caption insertion returns .unverified
        let unverified = makeEnv()
        unverified.captionResult = .unverified
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, content: .imageWithCaption, environment: unverified)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .imageAttachedCaptionUnverified)
        }
        XCTAssertEqual(unverified.imageWrites.count, 1)
        XCTAssertEqual(unverified.captionWrites.count, 1)

        // Verify PL and EN error messages are clear and never claim success or retry
        usePolishInterface()
        XCTAssertEqual(
            T3VoiceActionError.imageAttachedCaptionSkipped.errorDescription,
            "Obraz jest już w szkicu T3, ale nie wstawiono opisu, bo zmienił się cel lub wpis. Sprawdź szkic i wklej opis ręcznie. Niczego nie wysłano."
        )
        XCTAssertEqual(
            T3VoiceActionError.imageAttachedCaptionUnverified.errorDescription,
            "Obraz jest już w szkicu T3, ale nie udało się potwierdzić opisu. Sprawdź szkic w T3 przed wysłaniem. Niczego nie wysłano."
        )
        XCTAssertEqual(
            NoteError.missingCaption.errorDescription,
            "Ten obraz nie ma opisu. Dodaj go na Półce lub powtórz komendę bez „z opisem”."
        )

        AppLocalization.shared.setSelection(.english)
        defer { AppLocalization.shared.setSelection(.polish) }
        XCTAssertEqual(
            T3VoiceActionError.imageAttachedCaptionSkipped.errorDescription,
            "The image is already in the T3 draft, but the caption was not inserted because the target or entry changed. Check the draft and paste the caption manually. Nothing was sent."
        )
        XCTAssertEqual(
            T3VoiceActionError.imageAttachedCaptionUnverified.errorDescription,
            "The image is already in the T3 draft, but the caption could not be verified. Check the draft in T3 before sending. Nothing was sent."
        )
        XCTAssertEqual(
            NoteError.missingCaption.errorDescription,
            "This image has no caption. Add one on the Shelf or repeat the command without “with its caption”."
        )
    }

    func testImageWithCaptionCancellationAfterImageDoesNotInsertCaption() async throws {
        let archive = makeShelf()
        try await archive.save(
            ClipNote(kind: .screen, source: "", caption: "Opis po anulowaniu", hasImage: true),
            image: try syntheticJPEG()
        )
        let env = MockT3VoiceEnvironment()
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
        env.onAfterImage = { withUnsafeCurrentTask { $0?.cancel() } }

        let task = Task {
            try await T3VoiceAction.shelfDraft(
                from: archive,
                newThread: true,
                content: .imageWithCaption,
                environment: env
            )
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled transfer must stop before inserting caption")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(env.imageWrites.count, 1)
        XCTAssertTrue(env.captionWrites.isEmpty && env.copiedToClipboard.isEmpty)
    }

    func testExactShelfTextMatchRejectsSameLengthMismatchAndStrayNewline() {
        XCTAssertTrue(T3VoiceAction.isExactShelfTextMatch(actual: "Opis 6.3", expected: "Opis 6.3"))
        XCTAssertFalse(T3VoiceAction.isExactShelfTextMatch(actual: "Inny 6.3", expected: "Opis 6.3"))
        XCTAssertFalse(T3VoiceAction.isExactShelfTextMatch(actual: "Opis 6.3\n", expected: "Opis 6.3"))
        XCTAssertFalse(T3VoiceAction.isExactShelfTextMatch(actual: " Opis 6.3", expected: "Opis 6.3"))
        XCTAssertFalse(T3VoiceAction.isExactShelfTextMatch(actual: nil, expected: "Opis 6.3"))
        XCTAssertFalse(T3VoiceAction.isExactShelfTextMatch(actual: "", expected: ""))
    }

    func testImageAttachmentUsesSelectedOrNumberedEntryAndNotTheCaption() async throws {
        let archive = makeShelf()
        let image = ClipNote(created: .distantPast, kind: .screen, source: "", caption: "Not a prompt", hasImage: true)
        try await archive.save(image, image: syntheticJPEG())
        let env = MockT3VoiceEnvironment()
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", characterCount: 0)
        _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: true, content: .image, environment: env)
        XCTAssertEqual(env.imageWrites.first?.id, "fresh")
        let newer = ClipNote(kind: .text, source: "", caption: "Another entry")
        try await archive.save(newer)
        let shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail(); return .init() }
        defer { shelf.closeWindowForTesting() }
        _ = try await shelf.perform(.select(2))
        let position = try shelf.draftPosition(nil)
        XCTAssertEqual(position, 2)
        _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, position: position,
                                              expected: shelf.selection(in: shelf.visibleRows), environment: env)
        XCTAssertEqual(env.imageWrites.count, 2)
        XCTAssertNil(env.imageWrites.last?.id)
        for write in env.imageWrites {
            XCTAssertTrue(write.png.starts(with: [137, 80, 78, 71]))
            XCTAssertEqual(NSBitmapImageRep(data: write.png)?.pixelsWide, NSBitmapImageRep(data: try syntheticJPEG())?.pixelsWide)
        }
        XCTAssertTrue(env.shelfWrites.isEmpty && env.copiedToClipboard.isEmpty && env.pastedDrafts.isEmpty)
    }

    func testImageRequestRefusesTextAndChangedImageOrWrongTarget() async throws {
        let archive = makeShelf()
        let env = MockT3VoiceEnvironment()
        try await archive.save(ClipNote(created: .distantPast, kind: .text, source: "", caption: "Not a screenshot"))
        func refused(_ kind: NoteCommand.Content) async {
            do {
                _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: true, content: kind, environment: env)
                XCTFail("No fallback to text or another image")
            } catch { XCTAssertTrue(error is NoteError || error is T3VoiceActionError) }
        }
        await refused(.image)
        try await archive.save(ClipNote(kind: .screen, source: "", caption: "Private", hasImage: true), image: syntheticJPEG())
        await refused(.text)
        XCTAssertEqual(env.openCalls, 0)
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", characterCount: 17)
        await refused(.image)
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", characterCount: 0)
        env.onNewDraft = { try? await archive.save(ClipNote(created: .distantFuture, kind: .text, source: "", caption: "Changed")) }
        await refused(.image)
        XCTAssertTrue(env.imageWrites.isEmpty && env.shelfWrites.isEmpty && env.copiedToClipboard.isEmpty)
    }

    func testShelfPasteRestoresPreviousItemsAndProtectsANewerCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let png = try XCTUnwrap(NSBitmapImageRep(data: syntheticJPEG())?.representation(using: .png, properties: [:]))
        board.clearContents()
        board.setString("Before", forType: .string)
        try await T3ShelfPaste.withImage(png, on: board, ready: { true }) {
            XCTAssertEqual(board.data(forType: .png), png)
            XCTAssertNil(board.string(forType: .string))
        }
        XCTAssertEqual(board.string(forType: .string), "Before")
        try await T3ShelfPaste.withImage(png, on: board, ready: { true }) {
            board.clearContents()
            board.setString("Newer", forType: .string)
        }
        XCTAssertEqual(board.string(forType: .string), "Newer")
        do {
            try await T3ShelfPaste.withImage(png, on: board, ready: { false }) { XCTFail() }
            XCTFail()
        } catch { XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable) }
        XCTAssertEqual(board.string(forType: .string), "Newer")
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        let stamp = board.changeCount
        do {
            try await T3ShelfPaste.withImage(png, on: board, ready: { true }) { XCTFail() }
            XCTFail()
        } catch { XCTAssertEqual(error as? NoteError, .restricted) }
        XCTAssertEqual(board.changeCount, stamp)
        // Cancelled after paste: still protects a newer copy written while waiting for T3 to consume the image.
        board.clearContents()
        board.setString("BeforeCancel", forType: .string)
        let cancelledTask = Task {
            try await T3ShelfPaste.withImage(png, on: board, ready: { true }) {
                withUnsafeCurrentTask { $0?.cancel() }
                board.clearContents()
                board.setString("NewerAfterCancel", forType: .string)
            }
        }
        try await cancelledTask.value
        XCTAssertEqual(board.string(forType: .string), "NewerAfterCancel")
    }

    func testShelfImagePasteRefusesWhenClipboardIsReplacedDuringTheFinalCheck() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let png = try XCTUnwrap(NSBitmapImageRep(data: syntheticJPEG())?.representation(using: .png, properties: [:]))
        board.clearContents()
        board.setString("Before", forType: .string)
        do {
            try await T3ShelfPaste.withImage(png, on: board, ready: {
                XCTAssertTrue(T3ShelfPaste.holdsOnly(png, board))
                // Same PNG plus a second item: not our single item any more, and never restored over.
                let image = NSPasteboardItem()
                image.setData(png, forType: .png)
                let extra = NSPasteboardItem()
                extra.setString("Extra", forType: .string)
                board.clearContents()
                board.writeObjects([image, extra])
                return true
            }) { XCTFail("No ⌘V after the clipboard changed") }
            XCTFail()
        } catch { XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable) }
        XCTAssertEqual(board.pasteboardItems?.count, 2)
        XCTAssertFalse(T3ShelfPaste.holdsOnly(png, board))
    }

    func testStrictEmptyWritableCheckMatchesAssessOnMetadata() {
        let base = T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Ask anything", isEnabled: true, isValueSettable: true)
        var counted = base
        counted.characterCount = 0
        XCTAssertTrue(T3PromptFieldClassifier.isConfirmedEmptyWritable(counted))
        var boolOnly = base
        boolOnly.hasNonEmptyValue = false
        XCTAssertEqual(T3PromptFieldClassifier.assess(boolOnly), .confirmedEmptyPrompt)
        XCTAssertTrue(T3PromptFieldClassifier.isConfirmedEmptyWritable(boolOnly))
        var refused: [T3FocusedFieldMetadata] = [base]
        let changes: [(inout T3FocusedFieldMetadata) -> Void] = [
            { $0.hasNonEmptyValue = true },
            { $0.characterCount = 1 },
            { $0.hasNonEmptyValue = false; $0.isValueSettable = nil },
            { $0.hasNonEmptyValue = false; $0.isValueSettable = false },
            { $0.hasNonEmptyValue = false; $0.placeholder = "Twoja odpowiedź" },
        ]
        for change in changes {
            var field = base
            change(&field)
            refused.append(field)
        }
        for field in refused { XCTAssertFalse(T3PromptFieldClassifier.isConfirmedEmptyWritable(field), "\(field)") }
        XCTAssertFalse(T3PromptFieldClassifier.isConfirmedEmptyWritable(nil))
    }

    func testValueProbeOnlyForQualifiedPromptAndOnlyEmptyOrSingleT3Newline() {
        let prompt = T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Ask anything", isEnabled: true, isValueSettable: true)
        XCTAssertTrue(T3PromptFieldClassifier.shouldProbeValue(prompt))
        var rejected = [prompt, prompt, prompt, prompt, prompt]
        rejected[0].placeholder = "Type your answer"
        rejected[1].placeholder = "Search"
        rejected[2].isSecure = true
        rejected[3].placeholder = "Notes"
        rejected[4].characterCount = 0
        for field in rejected { XCTAssertFalse(T3PromptFieldClassifier.shouldProbeValue(field), "\(field)") }
        XCTAssertTrue(T3PromptFieldClassifier.isEmptyValue("", role: "AXTextArea"))
        XCTAssertTrue(T3PromptFieldClassifier.isEmptyValue("\n", role: "AXTextArea"))
        XCTAssertTrue(T3PromptFieldClassifier.isEmptyValue("", role: "AXTextField"))
        for value in [" ", "\n\n", " \n", "x", "\t"] {
            XCTAssertFalse(T3PromptFieldClassifier.isEmptyValue(value, role: "AXTextArea"), value.debugDescription)
        }
        XCTAssertFalse(T3PromptFieldClassifier.isEmptyValue("\n", role: "AXTextField"))
    }

    func testPinnedFieldKindRefusesSubstitutedElement() {
        let pinned = T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Ask anything", domIdentifier: "prompt-editor")
        var same = pinned
        same.characterCount = 0
        XCTAssertTrue(T3PromptFieldClassifier.isSameFieldKind(pinned: pinned, current: same))
        var others = [pinned, pinned, pinned, pinned]
        others[0].role = "AXTextField"
        others[1].subrole = "AXSearchField"
        others[2].domIdentifier = "answer-input"
        others[3].isSecure = true
        for field in others { XCTAssertFalse(T3PromptFieldClassifier.isSameFieldKind(pinned: pinned, current: field)) }
        XCTAssertFalse(T3PromptFieldClassifier.isSameFieldKind(pinned: .init(), current: .init()))
    }

    func testColdT3ManualAccessibilityIsPreparedOnceAndRetriedAfterFailure() {
        var preparation = T3ManualAXPreparation()
        var calls = 0
        XCTAssertFalse(preparation.prepareSynchronously(pid: 7) { _ in calls += 1; return false })
        XCTAssertTrue(preparation.prepareSynchronously(pid: 7) { _ in calls += 1; return true })
        XCTAssertFalse(preparation.prepareSynchronously(pid: 7) { _ in calls += 1; return true })
        XCTAssertEqual(calls, 2)
        // The async focus probe shares the same state: no second switch for a prepared PID.
        XCTAssertFalse(preparation.begin(pid: 7))
        XCTAssertTrue(preparation.begin(pid: 8))
        preparation.failed(pid: 8)
        XCTAssertEqual(preparation.prepared, [7])
    }

    func testDraftFallbackDoesNotReplaceProtectedClipboard() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"] {
            board.clearContents()
            board.setData(Data(), forType: .init(type))
            let stamp = board.changeCount
            XCTAssertFalse(T3DraftClipboard.copy("Próba", to: board, onlyIfChangeCount: nil))
            XCTAssertEqual(board.changeCount, stamp)
        }
    }

    func testAttachmentLabelsReferOnlyToAnImage() {
        for label in ["Remove image.png", "Usuń obraz image.png", "Usuń image.png", "Usuń zdjęcie"] {
            XCTAssertTrue(T3PromptFieldClassifier.isImageRemovalLabel(label))
        }
        for label in ["Dodaj obraz", "Usuń wątek", "image.png"] {
            XCTAssertFalse(T3PromptFieldClassifier.isImageRemovalLabel(label))
        }
    }

    func testEmptyT3LineIsNotAnExistingDraft() {
        var field = T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Zapytaj o cokolwiek", characterCount: 1)
        XCTAssertTrue(T3PromptFieldClassifier.isEmptyEditorLine(field, value: "\n"))
        for value in ["x", " ", "a\n"] { XCTAssertFalse(T3PromptFieldClassifier.isEmptyEditorLine(field, value: value)) }
        for name in ["Type a message…", "Wpisz wiadomość", "Follow up…"] {
            field.placeholder = name
            XCTAssertTrue(T3PromptFieldClassifier.isEmptyEditorLine(field, value: "\n"))
        }
        field.isSecure = true
        func forbidden() -> String { XCTFail(); return "" }
        XCTAssertFalse(T3PromptFieldClassifier.isEmptyEditorLine(field, value: forbidden()))
    }

    func testSecondShelfEntryGoesToT3WithWindowClosedAndNeverFallsBack() async throws {
        let archive = makeShelf()
        for i in [3, 1, 2] {
            try await archive.save(ClipNote(created: Date(timeIntervalSince1970: Double(4 - i)),
                                            kind: .text, source: "", caption: "Wpis \(i)"))
        }
        let env = MockT3VoiceEnvironment()
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", characterCount: 0)
        let command = LocalCommand.recognize("Wklej drugi wpis z półki do T3")
        guard case .glide(.note(.draftT3(let newThread, let position, _, _, _))) = command else {
            return XCTFail("The command must stay local")
        }
        _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: newThread,
                                              position: XCTUnwrap(position), environment: env)
        XCTAssertEqual(env.newDraftCalls, 0)
        XCTAssertEqual(env.shelfWrites.map(\.text), ["Wpis 2"])
        for n in [0, 4, Int.max] {
            do {
                _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, position: n, environment: env)
                XCTFail("Missing position must fail")
            } catch { XCTAssertEqual(error as? NoteError, .missingPosition) }
        }
        let older = try await archive.resolvedEntry(at: 3)
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, position: 2, expected: older, environment: env)
            XCTFail("Stale visible list must fail")
        } catch { XCTAssertEqual(error as? NoteError, .unreadable) }
        XCTAssertEqual(env.openCalls, 1)
        XCTAssertTrue(env.copiedToClipboard.isEmpty && env.pastedDrafts.isEmpty)
    }

    func testShelfTransferUsesLatestArchiveEntryAsLiteralDraftWithNoClipboard() async throws {
        let archive = makeShelf()
        let older = ClipNote(created: .distantPast, kind: .text, source: "Other", caption: "Nie ten tekst")
        let latest = ClipNote(kind: .text, source: "", caption: "Otwórz Safari. Nie wysyłaj!\nZażółć 6.3.")
        try await archive.save(older)
        try await archive.save(latest)
        let env = MockT3VoiceEnvironment()
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
        let answer = try await T3VoiceAction.shelfDraft(from: archive, newThread: true, environment: env)
        XCTAssertTrue(answer.contains("Niczego nie wysłano"))
        XCTAssertEqual(env.newDraftCalls, 1)
        XCTAssertEqual(env.shelfWrites.map(\.text), [latest.caption])
        XCTAssertEqual(env.shelfWrites.first?.id, "fresh")
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertTrue(env.copiedToClipboard.isEmpty)
    }

    func testShelfExistingPromptUsesQuoteEvenWhenCaptionExists() async throws {
        let archive = makeShelf()
        try await archive.save(ClipNote(kind: .selection, source: "Example", caption: "Opis", quote: "Cytat"))
        let env = MockT3VoiceEnvironment()
        env.focusedField = .init(role: "AXTextArea", description: "Message composer", characterCount: 0)
        _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, environment: env)
        XCTAssertEqual(env.newDraftCalls, 0)
        XCTAssertEqual(env.shelfWrites.map(\.text), ["Cytat"])
        XCTAssertNil(env.shelfWrites.first?.id)
        XCTAssertTrue(env.copiedToClipboard.isEmpty)
    }

    func testShelfTransferRefusesMissingImageOrUnreadableEntryBeforeOpeningT3() async throws {
        let archive = makeShelf()
        let env = MockT3VoiceEnvironment()
        func rejected() async {
            do {
                _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: true, environment: env)
                XCTFail("No source should leave this shelf")
            } catch { XCTAssertTrue(error is NoteError) }
        }
        await rejected()
        try await archive.save(ClipNote(created: .distantPast, kind: .text, source: "", caption: "Older"))
        let image = ClipNote(kind: .screen, source: "", caption: "Not the text", hasImage: true)
        try await archive.save(image, image: Data([1]))
        await rejected()
        try Data([0]).write(to: archive.directory(for: image.id).appendingPathComponent("note.json"))
        await rejected()
        XCTAssertEqual(env.openCalls, 0)
        XCTAssertTrue(env.shelfWrites.isEmpty && env.copiedToClipboard.isEmpty)
    }

    func testShelfTransferDoesNotUseExistingThreadOrClipboardWhenUnconfirmed() async throws {
        let archive = makeShelf()
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Only here"))
        let env = MockT3VoiceEnvironment()
        func rejected(_ reason: T3VoiceActionError) async {
            do {
                _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: true, environment: env)
                XCTFail("Expected safe refusal")
            } catch { XCTAssertEqual(error as? T3VoiceActionError, reason) }
        }
        env.isFrontmost = false
        env.waitFrontmostResult = false
        await rejected(.shelfFieldUnavailable)
        XCTAssertEqual(env.newDraftCalls, 0)
        env.isFrontmost = true
        env.newDraftID = nil
        await rejected(.newDraftUnconfirmed)
        env.newDraftID = "verified"
        await rejected(.shelfFieldUnavailable)
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", characterCount: 9)
        await rejected(.shelfFieldUnavailable)
        env.focusedField = .init(role: "AXTextArea", placeholder: "Terminal prompt", characterCount: 0)
        await rejected(.shelfFieldUnavailable)
        XCTAssertTrue(env.shelfWrites.isEmpty)
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", characterCount: 0)
        env.writeOK = false
        await rejected(.shelfInsertionUnverified)
        XCTAssertEqual(env.shelfWrites.count, 1)
        XCTAssertTrue(env.pastedDrafts.isEmpty && env.copiedToClipboard.isEmpty)
    }

    func testShelfTransferCancellationDuringNewDraftDoesNotInsert() async throws {
        let archive = makeShelf()
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Cancelled text"))
        let env = MockT3VoiceEnvironment()
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", characterCount: 0)
        env.onNewDraft = { withUnsafeCurrentTask { $0?.cancel() } }
        let task = Task { try await T3VoiceAction.shelfDraft(from: archive, newThread: true, environment: env) }
        do {
            _ = try await task.value
            XCTFail("Cancelled transfer should stop")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(env.newDraftCalls, 1)
        XCTAssertTrue(env.shelfWrites.isEmpty && env.copiedToClipboard.isEmpty)
    }

    func testShelfChangeWhileOpeningNewThreadDoesNotSendStaleText() async throws {
        let archive = makeShelf()
        try await archive.save(ClipNote(created: .distantPast, kind: .text, source: "", caption: "Original"))
        let env = MockT3VoiceEnvironment()
        env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", characterCount: 0)
        env.onNewDraft = {
            try? await archive.save(ClipNote(kind: .text, source: "", caption: "Newer"))
        }
        do {
            _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: true, environment: env)
            XCTFail("A changed source must be refused")
        } catch { XCTAssertTrue(error is NoteError) }
        XCTAssertTrue(env.shelfWrites.isEmpty && env.copiedToClipboard.isEmpty)
    }

    func testShelfTransferOnlyAcceptsDraftRoutes() throws {
        let a = try XCTUnwrap(URL(string: "app://t3/#/draft/before"))
        let b = try XCTUnwrap(URL(string: "app://t3/#/draft/after"))
        let wrong = try XCTUnwrap(URL(string: "https://example.invalid/#/draft/after"))
        XCTAssertNil(T3VoiceAction.newDraftID(from: a, to: a))
        XCTAssertNil(T3VoiceAction.newDraftID(from: a, to: wrong))
        XCTAssertEqual(T3VoiceAction.newDraftID(from: a, to: b), "after")
        for route in ["https://localhost/draft/fresh?x=1", "file:///index.html#/draft/fresh?x=1"] {
            XCTAssertEqual(T3VoiceAction.draftID(in: try XCTUnwrap(URL(string: route))), "fresh")
        }
        for route in ["https://localhost/team/thread", "https://localhost/draft/", "https://localhost/other/draft/fresh", "https://localhost/draft/fresh/other"] {
            XCTAssertNil(T3VoiceAction.draftID(in: try XCTUnwrap(URL(string: route))))
        }
    }

    private func makeShelf() -> NoteArchive {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return NoteArchive(root: url)
    }

    // MARK: - Classifier Tests

    func testClassifierConfirmsEmptyPromptField() {
        let meta = T3FocusedFieldMetadata(
            role: "AXTextArea",
            description: "Message composer",
            placeholder: "Ask anything",
            domIdentifier: "prompt-editor",
            domClasses: ["composer-input", "is-empty"],
            isEnabled: true,
            isValueSettable: true,
            isSecure: false,
            characterCount: 0,
            hasNonEmptyValue: nil
        )
        // Also confirms "is-empty" does not false-trigger "pty" terminal detection.
        XCTAssertEqual(T3PromptFieldClassifier.assess(meta), .confirmedEmptyPrompt)
    }

    func testClassifierConfirmsEmptyPromptUsingBooleanValueSignal() {
        let meta = T3FocusedFieldMetadata(
            role: "AXTextArea",
            placeholder: "Wpisz prompt",
            isEnabled: true,
            isValueSettable: true,
            isSecure: false,
            characterCount: nil,
            hasNonEmptyValue: false
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(meta), .confirmedEmptyPrompt)
    }

    func testClassifierDetectsNonEmptyPromptWithoutReadingText() {
        let byCount = T3FocusedFieldMetadata(
            role: "AXTextArea",
            placeholder: "Ask for follow-up",
            isEnabled: true,
            isValueSettable: true,
            characterCount: 14
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(byCount), .nonEmptyField)

        let byBool = T3FocusedFieldMetadata(
            role: "AXTextField",
            description: "Prompt input",
            isEnabled: true,
            isValueSettable: true,
            characterCount: nil,
            hasNonEmptyValue: true
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(byBool), .nonEmptyField)
    }

    func testClassifierRejectsTerminalFields() {
        let xterm = T3FocusedFieldMetadata(
            role: "AXTextArea",
            description: "Terminal input",
            domClasses: ["xterm-helper-textarea"],
            isEnabled: true,
            isValueSettable: true,
            characterCount: 0
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(xterm), .unsafeOrOtherField(reason: "terminal"))

        let shellPrompt = T3FocusedFieldMetadata(
            role: "AXTextArea",
            title: "Shell prompt",
            isEnabled: true,
            isValueSettable: true,
            characterCount: 0
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(shellPrompt), .unsafeOrOtherField(reason: "terminal"))
    }

    func testClassifierRejectsSecureAndOtherFields() {
        let secureSubrole = T3FocusedFieldMetadata(
            role: "AXTextField",
            subrole: kAXSecureTextFieldSubrole as String,
            placeholder: "Prompt token",
            isEnabled: true,
            isValueSettable: true,
            characterCount: 0
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(secureSubrole), .unsafeOrOtherField(reason: "pole poufne"))

        let apiKey = T3FocusedFieldMetadata(
            role: "AXTextField",
            placeholder: "API key",
            isEnabled: true,
            isValueSettable: true,
            isSecure: false,
            characterCount: 0
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(apiKey), .unsafeOrOtherField(reason: "pole poufne"))

        let search = T3FocusedFieldMetadata(
            role: "AXTextField",
            subrole: kAXSearchFieldSubrole as String,
            placeholder: "Search messages",
            isEnabled: true,
            isValueSettable: true,
            characterCount: 0
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(search), .unsafeOrOtherField(reason: "inne pole"))

        let branch = T3FocusedFieldMetadata(
            role: "AXTextField",
            title: "Branch name",
            isEnabled: true,
            isValueSettable: true,
            characterCount: 0
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(branch), .unsafeOrOtherField(reason: "inne pole"))
    }

    func testClassifierReturnsUncertainWhenFieldIsNotPositivelyConfirmed() {
        XCTAssertEqual(T3PromptFieldClassifier.assess(nil), .uncertain)

        let webArea = T3FocusedFieldMetadata(
            role: "AXWebArea",
            description: "Prompt",
            isEnabled: true,
            isValueSettable: true,
            characterCount: 0
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(webArea), .uncertain)

        let missingPromptCue = T3FocusedFieldMetadata(
            role: "AXTextArea",
            description: "Task description",
            isEnabled: true,
            isValueSettable: true,
            characterCount: 0
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(missingPromptCue), .uncertain)

        let unknownEmptiness = T3FocusedFieldMetadata(
            role: "AXTextArea",
            placeholder: "Ask anything",
            isEnabled: true,
            isValueSettable: true,
            characterCount: nil,
            hasNonEmptyValue: nil
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(unknownEmptiness), .uncertain)
    }

    // MARK: - Question-form answer fields are never the composer (synthetic metadata only)

    private static let answerFields: [T3FocusedFieldMetadata] = [
        .init(role: "AXTextArea", placeholder: "Type your answer…", isEnabled: true, isValueSettable: true, characterCount: 0),
        .init(role: "AXTextArea", description: "Question 1 of 2", placeholder: "Reply…",
              isEnabled: true, isValueSettable: true, characterCount: 0),
        .init(role: "AXTextArea", title: "Pytanie 1/2", placeholder: "Odpowiedz…",
              isEnabled: true, isValueSettable: true, characterCount: 0),
        .init(role: "AXTextArea", placeholder: "Wpisz odpowiedź", isEnabled: true, isValueSettable: true, characterCount: 0),
        .init(role: "AXTextField", placeholder: "Wpisz", domClasses: ["ask-user-question", "reply-input"],
              isEnabled: true, isValueSettable: true, characterCount: 0),
        .init(role: "AXTextArea", description: "Answer", placeholder: "Follow up…",
              isEnabled: true, isValueSettable: true, characterCount: 0),
        .init(role: "AXTextArea", placeholder: "Twoja odpowiedź", domIdentifier: "message-input",
              isEnabled: true, isValueSettable: true, characterCount: 0),
    ]

    func testClassifierRejectsQuestionAnswerFieldsDespiteGenericReplyCues() {
        for field in Self.answerFields {
            let label = field.placeholder ?? ""
            XCTAssertEqual(T3PromptFieldClassifier.assess(field), .unsafeOrOtherField(reason: "pole odpowiedzi na pytanie"), label)
            var boolOnly = field
            boolOnly.characterCount = nil
            boolOnly.hasNonEmptyValue = false
            XCTAssertEqual(T3PromptFieldClassifier.assess(boolOnly), .unsafeOrOtherField(reason: "pole odpowiedzi na pytanie"), label)
            var line = field
            line.characterCount = 1
            func forbidden() -> String? { XCTFail("An answer field's text is never read: \(label)"); return "\n" }
            XCTAssertFalse(T3PromptFieldClassifier.isEmptyEditorLine(line, value: forbidden()), label)
        }
    }

    func testClassifierKeepsEveryNormalComposerAfterAnswerFieldRule() {
        let composers: [T3FocusedFieldMetadata] = [
            .init(role: "AXTextArea", placeholder: "Ask anything"),
            .init(role: "AXTextArea", placeholder: "Type a message…"),
            .init(role: "AXTextArea", placeholder: "Wpisz wiadomość"),
            .init(role: "AXTextArea", placeholder: "Follow up…"),
            .init(role: "AXTextArea", placeholder: "Ask for follow-up"),
            .init(role: "AXTextArea", placeholder: "Reply…"),
            .init(role: "AXTextArea", placeholder: "Odpowiedz…"),
            .init(role: "AXTextArea", placeholder: "Zapytaj o cokolwiek"),
            .init(role: "AXTextArea", description: "Message composer", domIdentifier: "prompt-editor",
                  domClasses: ["composer-input", "is-empty"]),
        ]
        for var field in composers {
            field.isEnabled = true
            field.isValueSettable = true
            field.characterCount = 0
            XCTAssertEqual(T3PromptFieldClassifier.assess(field), .confirmedEmptyPrompt,
                           field.placeholder ?? field.description ?? "")
        }
    }

    func testActiveT3ShortcutRefusesAnswerFieldWithoutLaunchingInsertingOrRetrying() async throws {
        let archive = makeShelf()
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Tekst z półki"))
        let shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail("No capture"); return .init() }
        defer { shelf.closeWindowForTesting() }

        for field in Self.answerFields {
            let label = field.placeholder ?? ""
            let env = MockT3VoiceEnvironment()
            env.focusedField = field
            env.currentDocumentID = "app://t3/#/thread/one"
            XCTAssertNil(T3VoiceAction.activeShelfRecipient(environment: env), label)
            var approvalCalls = 0
            do {
                _ = try await shelf.perform(
                    .draftT3(newThread: false, position: 1, content: .text, scope: .texts, activeT3Only: true),
                    t3: env,
                    approve: { _ in approvalCalls += 1 }
                )
                XCTFail("An answer field must never take a Shelf entry: \(label)")
            } catch {
                XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable, label)
            }
            // One direct check plus exactly one inside the command: no retry, no launch, no activation.
            XCTAssertEqual(env.activeRecipientCalls, 2, label)
            XCTAssertEqual(env.openCalls, 0, label)
            XCTAssertEqual(env.newDraftCalls, 0, label)
            XCTAssertEqual(env.inspectCalls, 0, label)
            XCTAssertEqual(approvalCalls, 0, label)
            XCTAssertTrue(env.shelfWrites.isEmpty && env.imageWrites.isEmpty && env.captionWrites.isEmpty, label)
            XCTAssertTrue(env.pastedDrafts.isEmpty && env.copiedToClipboard.isEmpty, label)
        }
    }

    /// One look at the active T3 tells “can't be read yet” from a refusal. Only the first may be looked at again.
    func testActiveT3ReadTellsUnreadableFocusFromARefusal() {
        let prompt = T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Ask anything",
                                            isValueSettable: true, characterCount: 0)
        func read(_ field: T3FocusedFieldMetadata?,
                  _ change: (MockT3VoiceEnvironment) -> Void = { _ in }) -> T3ActiveRecipientRead {
            let env = MockT3VoiceEnvironment()
            env.focusedField = field
            change(env)
            let result = T3VoiceAction.readActiveShelfRecipient(environment: env)
            XCTAssertEqual(env.activeRecipientCalls, 1)
            XCTAssertEqual(env.openCalls, 0)
            return result
        }
        guard case .ready = read(prompt) else { return XCTFail("The empty message field is ready") }

        let unreadable: [(String, T3ActiveRecipientRead)] = [
            ("no focused element", read(nil) { $0.currentFieldID = nil }),
            ("no metadata", read(T3FocusedFieldMetadata())),
            // A title is the page's or the window's, not a label of the field.
            ("page", read(.init(role: "AXWebArea", title: "Pytanie o branch"))),
            ("window", read(.init(role: "AXWindow", title: "Search settings"))),
            ("prompt without its identity", read(prompt) { $0.currentFieldID = nil }),
            ("prompt with unknown attachments", read(prompt) { $0.initialAttachmentCount = nil }),
        ]
        for (label, result) in unreadable {
            guard case .unreadable = result else { XCTFail("\(label): \(result)"); continue }
        }

        var occupied = prompt
        occupied.characterCount = 12
        var secure = T3FocusedFieldMetadata()
        secure.isSecure = true
        let refused: [(String, T3ActiveRecipientRead)] = [
            ("not in front", read(nil) { $0.isFrontmost = false }),
            ("not running", read(nil) { $0.activeT3Available = false }),
            ("draft in progress", read(occupied)),
            ("draft in progress without its identity", read(occupied) { $0.currentFieldID = nil }),
            ("attachment", read(prompt) { $0.initialAttachmentCount = 1 }),
            ("attachment without a focused element", read(nil) { $0.initialAttachmentCount = 1 }),
            ("secure field", read(secure)),
            ("search field", read(.init(role: "AXTextField", placeholder: "Search", isValueSettable: true, characterCount: 0))),
            ("button", read(.init(role: "AXButton", title: "Send"))),
        ]
        for (label, result) in refused { XCTAssertEqual(result, .refused, label) }
        for field in Self.answerFields { XCTAssertEqual(read(field), .refused, field.placeholder ?? "") }
    }

    /// What is known to be in the way refuses at once, whatever else is missing. Only a message field waits.
    func testActiveT3ReadPutsKnownObstaclesBeforeMissingData() {
        func read(_ field: T3FocusedFieldMetadata) -> T3ActiveRecipientRead {
            let env = MockT3VoiceEnvironment()
            env.focusedField = field
            return T3VoiceAction.readActiveShelfRecipient(environment: env)
        }
        let refused: [(String, T3FocusedFieldMetadata)] = [
            ("answer field without a role", .init(placeholder: "Type your answer")),
            ("answer field without a role, with a prompt cue", .init(description: "Pytanie 1/2", placeholder: "Odpowiedz…")),
            ("answer field without its emptiness", .init(role: "AXTextArea", placeholder: "Type your answer", isValueSettable: true)),
            ("password by its subrole", .init(subrole: kAXSecureTextFieldSubrole as String)),
            ("password by its label", .init(placeholder: "Hasło")),
            ("search without a role", .init(placeholder: "Search")),
            ("draft in progress without a role", .init(placeholder: "Ask anything", characterCount: 12)),
            ("draft in progress without a count", .init(role: "AXTextArea", placeholder: "Ask anything", hasNonEmptyValue: true)),
            ("unknown field without its emptiness", .init(role: "AXTextArea", isValueSettable: true)),
            ("disabled message field", .init(role: "AXTextArea", placeholder: "Ask anything", isEnabled: false)),
            ("read-only message field", .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: false)),
        ]
        for (label, field) in refused { XCTAssertEqual(read(field), .refused, label) }

        let unreadable: [(String, T3FocusedFieldMetadata)] = [
            ("message field without its emptiness", .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true)),
            ("message field without a role", .init(placeholder: "Ask anything", characterCount: 0)),
        ]
        for (label, field) in unreadable {
            guard case .unreadable = read(field) else { XCTFail("\(label): \(read(field))"); continue }
        }
    }

    /// A container that names an answer field refuses. Its title, or any label of a page, is not the field's.
    func testActiveT3ReadRefusesAContainerLabelledAsAnAnswerField() {
        func read(_ field: T3FocusedFieldMetadata) -> T3ActiveRecipientRead {
            let env = MockT3VoiceEnvironment()
            env.focusedField = field
            return T3VoiceAction.readActiveShelfRecipient(environment: env)
        }
        let refused: [(String, T3FocusedFieldMetadata)] = [
            ("group by its placeholder", .init(role: "AXGroup", placeholder: "Type your answer")),
            ("group by its description", .init(role: "AXGroup", description: "Pytanie 1/2")),
            ("group by its class", .init(role: "AXGroup", domClasses: ["ask-user-question"])),
            ("scroll area by its description", .init(role: "AXScrollArea", description: "Question 1 of 2")),
        ]
        for (label, field) in refused { XCTAssertEqual(read(field), .refused, label) }

        let unreadable: [(String, T3FocusedFieldMetadata)] = [
            ("group without labels", .init(role: "AXGroup")),
            ("group of the composer", .init(role: "AXGroup", placeholder: "Ask anything")),
            ("group with another label", .init(role: "AXGroup", description: "Search")),
            ("group with the page title", .init(role: "AXGroup", title: "Pytanie o branch")),
            ("page", .init(role: "AXWebArea", title: "Pytanie o branch", description: "Pytanie o branch")),
            ("window", .init(role: "AXWindow", title: "Pytanie o branch")),
        ]
        for (label, field) in unreadable {
            guard case .unreadable = read(field) else { XCTFail("\(label): \(read(field))"); continue }
        }
    }

    /// No look starts after the time is up, and their number is limited even if the clock stands still.
    func testSettledRecipientStopsLookingAtTheTimeLimitAndTheLookLimit() async {
        /// Refuses with `shelfFieldUnavailable` after `looks` looks, the one at submit included.
        func assertRefused(_ env: MockT3VoiceEnvironment, looks: Int, _ label: String,
                           now: () -> ContinuousClock.Instant) async {
            let submitted = T3VoiceAction.submittedLook(environment: env)
            do {
                _ = try await T3VoiceAction.settledShelfRecipient(submitted, environment: env, now: now)
                XCTFail("Accepted: \(label)")
            } catch {
                XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable, label)
            }
            XCTAssertEqual(env.activeRecipientCalls, looks, label)
        }
        let start = ContinuousClock.now
        let prompt = T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Ask anything",
                                            isValueSettable: true, characterCount: 0)

        // The second look took a second: the third, which would find the field, is not taken.
        let slow = MockT3VoiceEnvironment()
        var time = start
        slow.onActiveRead = { [unowned slow] look in
            if look == 2 { time = start.advanced(by: .seconds(1)) }
            if look == 3 { slow.focusedField = prompt }
        }
        await assertRefused(slow, looks: 2, "slow look") { time }

        // The second look finds the field, but its answer comes after the limit.
        let lateAnswer = MockT3VoiceEnvironment()
        time = start
        lateAnswer.onActiveRead = { [unowned lateAnswer] look in
            guard look == 2 else { return }
            lateAnswer.focusedField = prompt
            time = start.advanced(by: .seconds(1))
        }
        await assertRefused(lateAnswer, looks: 2, "late answer") { time }

        // The time was up before the first repeated look.
        let late = MockT3VoiceEnvironment()
        late.onActiveRead = { [unowned late] look in if look == 2 { late.focusedField = prompt } }
        var readings = 0
        await assertRefused(late, looks: 1, "late start") {
            readings += 1
            return start.advanced(by: .seconds(readings))
        }

        await assertRefused(MockT3VoiceEnvironment(), looks: 11, "clock standing still") { start }
    }

    /// T3's page is found in its window without the focused element, or not at all.
    func testPageScanFindsTheShallowestWebAreaWithinItsLimits() {
        var roleReads = 0
        func scan(_ tree: [String: [String]], failing: Set<String> = []) -> String? {
            func check(_ node: String) throws { if failing.contains(node) { throw T3AttachmentScan.Unreadable() } }
            roleReads = 0
            return T3PageScan.webArea(under: "window", role: { node in
                roleReads += 1
                try check(node)
                return node.hasPrefix("page") ? "AXWebArea" : "AXGroup"
            }, children: { node in
                try check("children of " + node)
                return tree[node] ?? []
            })
        }
        let tree = ["window": ["close button", "content"], "content": ["host"], "host": ["page"], "page": ["page embedded"]]
        XCTAssertEqual(scan(tree), "page")
        // A page nested in an earlier branch doesn't win over a shallower one.
        XCTAssertEqual(scan(["window": ["panel", "content"], "panel": ["frame"], "frame": ["page deep"], "content": ["page"]]), "page")
        XCTAssertNil(scan([:]))
        XCTAssertNil(scan(["window": ["content"], "content": ["host"]]))
        XCTAssertNil(scan(tree, failing: ["content"]))
        XCTAssertNil(scan(tree, failing: ["children of host"]))

        var deep = ["window": ["level 1"]]
        for level in 1..<T3PageScan.maxDepth { deep["level \(level)"] = ["level \(level + 1)"] }
        deep["level \(T3PageScan.maxDepth)"] = ["page"]
        XCTAssertNil(scan(deep), "too deep")
        XCTAssertEqual(roleReads, T3PageScan.maxDepth)

        XCTAssertNil(scan(["window": (0..<T3PageScan.maxNodes).map { "row \($0)" } + ["page"]]), "too many")
        XCTAssertLessThanOrEqual(roleReads, T3PageScan.maxNodes)
    }

    /// Children under “composer”: a failed read is unknown, never “no attachment”.
    func testAttachmentScanTellsAFailedReadFromNoAttachment() {
        func scan(_ tree: [String: [String]], failing: Set<String> = []) -> [String]? {
            func check(_ node: String) throws { if failing.contains(node) { throw T3AttachmentScan.Unreadable() } }
            return T3AttachmentScan.removeButtons(under: "composer", children: { node in
                try check(node)
                return tree[node] ?? []
            }, isRemoveButton: { node in
                try check(node)
                return node.hasPrefix("remove")
            })
        }
        let empty = ["composer": ["images", "editor"], "editor": ["send"]]
        let attached = ["composer": ["images", "editor"], "images": ["remove 1"], "editor": ["send"]]
        XCTAssertEqual(scan(empty), [])
        XCTAssertEqual(scan(attached), ["remove 1"])
        XCTAssertNil(scan([:]), "no composer")
        XCTAssertNil(scan(attached, failing: ["composer"]))
        XCTAssertNil(scan(attached, failing: ["images"]), "the branch with the remove button")
        XCTAssertNil(scan(attached, failing: ["remove 1"]), "the button itself")
        XCTAssertNil(scan(empty, failing: ["editor"]))
        // A known attachment stays an obstacle also when another branch failed.
        XCTAssertEqual(scan(attached, failing: ["editor"]), ["remove 1"])
    }

    func testAccessibilityStatusTellsAMissingAttributeFromAFailedCall() throws {
        XCTAssertEqual(try T3AttachmentScan.checked(.success, 1), 1)
        for absent in [AXError.noValue, .attributeUnsupported] {
            XCTAssertNil(try T3AttachmentScan.checked(absent, nil as Int?))
        }
        for failed in [AXError.cannotComplete, .invalidUIElement, .failure, .apiDisabled] {
            XCTAssertThrowsError(try T3AttachmentScan.checked(failed, nil as Int?))
        }
    }

    /// Full commands still paste a text when the number of attachments is unknown, and refuse a known one.
    func testFullTextCommandKeepsAcceptingAnUnknownAttachmentCount() async throws {
        let archive = makeShelf()
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Tekst z półki"))
        for count in [nil, 1] as [Int?] {
            let env = MockT3VoiceEnvironment()
            env.focusedField = Self.emptyPrompt
            env.initialAttachmentCount = count
            do {
                _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false, content: .text, environment: env)
                XCTAssertNil(count, "A known attachment must refuse")
            } catch {
                XCTAssertEqual(count, 1)
                XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable)
            }
            XCTAssertEqual(env.shelfWrites.map(\.text), count == nil ? ["Tekst z półki"] : [])
        }
    }

    func testFullCommandsRefuseAnswerFieldWithoutInsertingSendingOrRetrying() async throws {
        let archive = makeShelf()
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Tekst z półki"))

        for field in Self.answerFields {
            let label = field.placeholder ?? ""
            for newThread in [false, true] {
                let env = MockT3VoiceEnvironment()
                env.focusedField = field
                var approvalCalls = 0
                do {
                    _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: newThread, environment: env,
                                                          approveInsertion: { approvalCalls += 1 })
                    XCTFail("An answer field must never take a Shelf entry: \(label)")
                } catch {
                    XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable, label)
                }
                XCTAssertEqual(env.openCalls, 1, label)
                XCTAssertEqual(env.newDraftCalls, newThread ? 1 : 0, label)
                XCTAssertEqual(env.inspectCalls, 1, label)
                XCTAssertEqual(approvalCalls, 0, label)
                XCTAssertTrue(env.shelfWrites.isEmpty && env.imageWrites.isEmpty && env.captionWrites.isEmpty, label)
                XCTAssertTrue(env.pastedDrafts.isEmpty && env.copiedToClipboard.isEmpty, label)
            }

            let approved = MockT3VoiceEnvironment()
            approved.focusedField = field
            var approvalCalls = 0
            do {
                _ = try await T3VoiceAction.open(draft: "Sprawdź testy", environment: approved,
                                                 approveInsertion: { approvalCalls += 1 })
                XCTFail("An answer field must never take an approved draft: \(label)")
            } catch {
                XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable, label)
            }
            XCTAssertEqual(approved.openCalls, 1, label)
            XCTAssertEqual(approved.inspectCalls, 1, label)
            XCTAssertEqual(approvalCalls, 0, label)
            XCTAssertTrue(approved.shelfWrites.isEmpty && approved.pastedDrafts.isEmpty && approved.copiedToClipboard.isEmpty, label)

            // A spoken draft without approval keeps its existing clipboard fallback but never pastes.
            let voice = MockT3VoiceEnvironment()
            voice.focusedField = field
            voice.pasteResult = true
            let message = try await T3VoiceAction.open(draft: "Sprawdź testy", environment: voice)
            XCTAssertEqual(voice.openCalls, 1, label)
            XCTAssertTrue(voice.pastedDrafts.isEmpty, label)
            XCTAssertEqual(voice.copiedToClipboard, ["Sprawdź testy"], label)
            XCTAssertTrue(message.contains("pole odpowiedzi na pytanie"), label)
        }
    }

    func testUnavailableMessageAsksToReturnToEmptyFieldAndRepeatTheSameCommand() {
        usePolishInterface()
        XCTAssertEqual(
            T3VoiceActionError.shelfFieldUnavailable.errorDescription,
            "Nie widzę pustego pola wiadomości w T3. Wróć do pustego pola wiadomości i powtórz tę samą komendę."
        )
        AppLocalization.shared.setSelection(.english)
        defer { AppLocalization.shared.setSelection(.polish) }
        XCTAssertEqual(
            T3VoiceActionError.shelfFieldUnavailable.errorDescription,
            "Empty T3 prompt not confirmed. Go back to the empty message field and repeat the same command."
        )
        XCTAssertEqual(T3PromptFieldClassifier.assess(Self.answerFields[0]),
                       .unsafeOrOtherField(reason: "an answer field for a question"))
    }

    // MARK: - T3VoiceAction Orchestration Tests

    func testOpenWithoutDraftActivatesOnlyWithoutInspectingOrTouchingClipboard() async throws {
        let env = MockT3VoiceEnvironment()
        let message = try await T3VoiceAction.open(draft: nil, environment: env)

        XCTAssertEqual(message, "Otwarto T3 Code (Beta).")
        XCTAssertEqual(env.openCalls, 1)
        XCTAssertEqual(env.inspectCalls, 0)
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertTrue(env.copiedToClipboard.isEmpty)
    }

    func testOpenWithWhitespaceDraftBehavesLikeOpenOnly() async throws {
        let env = MockT3VoiceEnvironment()
        let message = try await T3VoiceAction.open(draft: "   \n ", environment: env)

        XCTAssertEqual(message, "Otwarto T3 Code (Beta).")
        XCTAssertEqual(env.inspectCalls, 0)
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertTrue(env.copiedToClipboard.isEmpty)
    }

    func testOpenThrowsWhenAppNotFound() async {
        let env = MockT3VoiceEnvironment()
        env.openError = T3VoiceActionError.appNotFound(
            bundleID: T3VoiceAction.bundleID,
            fallbackPath: T3VoiceAction.fallbackAppPath
        )

        do {
            _ = try await T3VoiceAction.open(draft: "Sprawdź logi", environment: env)
            XCTFail("Expected appNotFound error")
        } catch let error as T3VoiceActionError {
            XCTAssertEqual(
                error,
                .appNotFound(bundleID: T3VoiceAction.bundleID, fallbackPath: T3VoiceAction.fallbackAppPath)
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDraftPastesSafelyWhenEmptyPromptFieldIsConfirmed() async throws {
        let env = MockT3VoiceEnvironment()
        env.focusedField = T3FocusedFieldMetadata(
            role: "AXTextArea",
            placeholder: "Message composer",
            isEnabled: true,
            isValueSettable: true,
            characterCount: 0
        )
        env.pasteResult = true

        let message = try await T3VoiceAction.open(draft: "Sprawdź testy jednostkowe", environment: env)

        XCTAssertEqual(env.pastedDrafts, ["Sprawdź testy jednostkowe"])
        XCTAssertTrue(env.copiedToClipboard.isEmpty)
        XCTAssertTrue(message.contains("bez wysyłania"))
    }

    func testDraftFallsBackToClipboardWhenPasteVerificationFails() async throws {
        let env = MockT3VoiceEnvironment()
        env.focusedField = T3FocusedFieldMetadata(
            role: "AXTextArea",
            placeholder: "Ask anything",
            isEnabled: true,
            isValueSettable: true,
            characterCount: 0
        )
        env.pasteResult = false

        let message = try await T3VoiceAction.open(draft: "Przejrzyj diff", environment: env)

        XCTAssertEqual(env.pastedDrafts, ["Przejrzyj diff"])
        XCTAssertEqual(env.copiedToClipboard, ["Przejrzyj diff"])
        XCTAssertTrue(message.contains("⌘V"))
    }

    func testDraftNeverOverwritesNonEmptyPromptField() async throws {
        let env = MockT3VoiceEnvironment()
        env.focusedField = T3FocusedFieldMetadata(
            role: "AXTextArea",
            placeholder: "Ask anything",
            isEnabled: true,
            isValueSettable: true,
            characterCount: 25
        )

        let message = try await T3VoiceAction.open(draft: "Nowy szkic", environment: env)

        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertEqual(env.copiedToClipboard, ["Nowy szkic"])
        XCTAssertTrue(message.contains("⌘V"))
        XCTAssertTrue(message.contains("nie nadpisywałem"))
    }

    func testDraftNeverPastesIntoTerminalAndOffersClipboard() async throws {
        let env = MockT3VoiceEnvironment()
        env.focusedField = T3FocusedFieldMetadata(
            role: "AXTextArea",
            description: "Terminal input",
            domClasses: ["xterm-helper-textarea"],
            isEnabled: true,
            isValueSettable: true,
            characterCount: 0
        )

        let message = try await T3VoiceAction.open(draft: "rm -rf test", environment: env)

        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertEqual(env.copiedToClipboard, ["rm -rf test"])
        XCTAssertTrue(message.contains("terminal"))
        XCTAssertTrue(message.contains("⌘V"))
    }

    func testDraftFallsBackToClipboardWhenFieldIsUncertainOrNotFrontmost() async throws {
        let env = MockT3VoiceEnvironment()
        env.isFrontmost = false
        env.waitFrontmostResult = false

        let notFrontmostMsg = try await T3VoiceAction.open(draft: "Szkic 1", environment: env)
        XCTAssertEqual(env.inspectCalls, 0)
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertEqual(env.copiedToClipboard, ["Szkic 1"])
        XCTAssertTrue(notFrontmostMsg.contains("⌘V"))

        env.isFrontmost = true
        env.focusedField = T3FocusedFieldMetadata(role: "AXGroup", isEnabled: true)
        let uncertainMsg = try await T3VoiceAction.open(draft: "Szkic 2", environment: env)
        XCTAssertEqual(env.inspectCalls, 1)
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertEqual(env.copiedToClipboard, ["Szkic 1", "Szkic 2"])
        XCTAssertTrue(uncertainMsg.contains("⌘V"))
    }

    // MARK: - Cancellation (Stop or a mode change withdraws the right to act)

    private static let emptyPrompt = T3FocusedFieldMetadata(
        role: "AXTextArea",
        placeholder: "Ask anything",
        isEnabled: true,
        isValueSettable: true,
        characterCount: 0
    )

    /// Starts `open` in a task, waits for `gate` to be reached, cancels, then lets the late answer through.
    private func openCancelledAt(_ gate: DeferredTestReply, draft: String?, env: MockT3VoiceEnvironment) async -> Error? {
        let task = Task { try await T3VoiceAction.open(draft: draft, environment: env) }
        let entered = await gate.untilEntered()
        XCTAssertTrue(entered, "the late answer was never requested")
        task.cancel()
        gate.release()
        do {
            _ = try await task.value
            return nil
        } catch {
            return error
        }
    }

    func testCancelledBeforeStartNeverOpensOrActivatesT3() async {
        let env = MockT3VoiceEnvironment()
        env.focusedField = Self.emptyPrompt
        env.pasteResult = true
        let task = Task { try await T3VoiceAction.open(draft: "Szkic", environment: env) }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(env.openCalls, 0)
        XCTAssertEqual(env.inspectCalls, 0)
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertTrue(env.copiedToClipboard.isEmpty)
    }

    func testLateLaunchAfterCancelNeitherInspectsPastesNorCopies() async {
        let env = MockT3VoiceEnvironment()
        env.focusedField = Self.emptyPrompt
        env.pasteResult = true
        let gate = DeferredTestReply()
        env.openGate = gate

        let error = await openCancelledAt(gate, draft: "Szkic", env: env)

        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        XCTAssertEqual(env.openCalls, 1)
        XCTAssertEqual(env.inspectCalls, 0)
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertTrue(env.copiedToClipboard.isEmpty)
    }

    func testLateFrontmostAnswerAfterCancelSkipsClipboardFallback() async {
        let env = MockT3VoiceEnvironment()
        env.isFrontmost = false
        env.waitFrontmostResult = false
        let gate = DeferredTestReply()
        env.waitGate = gate

        let error = await openCancelledAt(gate, draft: "Szkic", env: env)

        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        XCTAssertEqual(env.inspectCalls, 0)
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertTrue(env.copiedToClipboard.isEmpty)
    }

    func testLateFocusInspectionAfterCancelNeverPastesOrCopies() async {
        let env = MockT3VoiceEnvironment()
        env.focusedField = Self.emptyPrompt
        env.pasteResult = true
        let gate = DeferredTestReply()
        env.inspectGate = gate

        let error = await openCancelledAt(gate, draft: "Szkic", env: env)

        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        XCTAssertEqual(env.inspectCalls, 1)
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertTrue(env.copiedToClipboard.isEmpty)
    }

    func testUnverifiedPasteAfterCancelSkipsClipboardFallback() async {
        let env = MockT3VoiceEnvironment()
        env.focusedField = Self.emptyPrompt
        env.pasteResult = false
        let gate = DeferredTestReply()
        env.pasteGate = gate

        let error = await openCancelledAt(gate, draft: "Przejrzyj diff", env: env)

        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        XCTAssertEqual(env.pastedDrafts, ["Przejrzyj diff"])
        XCTAssertTrue(env.copiedToClipboard.isEmpty)
    }

    func testUncancelledLateAnswersStillFinishNormally() async throws {
        let env = MockT3VoiceEnvironment()
        env.focusedField = Self.emptyPrompt
        env.pasteResult = false
        let gate = DeferredTestReply()
        env.inspectGate = gate

        let task = Task { try await T3VoiceAction.open(draft: "Szkic", environment: env) }
        let entered = await gate.untilEntered()
        XCTAssertTrue(entered)
        gate.release()
        let message = try await task.value

        XCTAssertEqual(env.pastedDrafts, ["Szkic"])
        XCTAssertEqual(env.copiedToClipboard, ["Szkic"])
        XCTAssertTrue(message.contains("⌘V"))
    }

    // MARK: - Clipboard after an unverified paste (private pasteboard only)

    func testUnverifiedPasteRestoresThePreviousClipboardOnlyWhileTheDraftIsStillOurs() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("Poprzedni schowek", forType: .string)
        let previous = T3DraftClipboard.snapshot(of: board)

        // Still ours: restored, and the single fallback may replace only that restored state.
        board.clearContents()
        board.setString("Szkic", forType: .string)
        let ours = board.changeCount
        XCTAssertTrue(T3DraftClipboard.restore(previous, to: board, ifChangeCount: ours))
        XCTAssertEqual(board.string(forType: .string), "Poprzedni schowek")
        XCTAssertTrue(T3DraftClipboard.copy("Szkic", to: board, onlyIfChangeCount: board.changeCount))
        XCTAssertEqual(board.string(forType: .string), "Szkic")

        // Taken by the user meanwhile: neither the restore nor the fallback overwrites it.
        board.clearContents()
        board.setString("Szkic", forType: .string)
        let stale = board.changeCount
        board.clearContents()
        board.setString("Nowszy od użytkownika", forType: .string)
        XCTAssertFalse(T3DraftClipboard.restore(previous, to: board, ifChangeCount: stale))
        XCTAssertFalse(T3DraftClipboard.copy("Szkic", to: board, onlyIfChangeCount: stale))
        XCTAssertEqual(board.string(forType: .string), "Nowszy od użytkownika")

        // No unverified paste pending: the plain fallback copies as before.
        XCTAssertTrue(T3DraftClipboard.copy("Szkic", to: board, onlyIfChangeCount: nil))
        XCTAssertEqual(board.string(forType: .string), "Szkic")
    }

    func testRefusedFallbackAfterUnverifiedPasteNeverClaimsACopy() async throws {
        let env = MockT3VoiceEnvironment()
        env.focusedField = Self.emptyPrompt
        env.pasteResult = false
        env.copyResult = false

        let message = try await T3VoiceAction.open(draft: "Szkic", environment: env)

        XCTAssertEqual(env.copiedToClipboard, ["Szkic"])
        XCTAssertTrue(message.contains("Nie udało się zapisać szkicu do schowka"), message)
        XCTAssertFalse(message.contains("⌘V"), message)
    }

    // MARK: - Strict approval (`approveInsertion`) for Shelf and T3 draft insertion

    private enum TestApprovalError: Error, Equatable {
        case declined
    }

    func testShelfDraftApprovalStopsWhenDraftDocumentChangesDuringApproval() async throws {
        let archive = makeShelf()
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Tekst z półki"))
        let env = MockT3VoiceEnvironment()
        env.focusedField = Self.emptyPrompt
        env.currentDocumentID = "app://t3/#/draft/A"
        env.currentDraftIDOverride = "A"
        var approvalCalls = 0

        do {
            _ = try await T3VoiceAction.shelfDraft(
                from: archive,
                newThread: false,
                environment: env,
                approveInsertion: {
                    approvalCalls += 1
                    XCTAssertEqual(env.shelfEvents, ["open", "inspect"])
                    env.currentDocumentID = "app://t3/#/draft/B"
                    env.currentDraftIDOverride = "B"
                }
            )
            XCTFail("Draft switch during approval must stop insertion")
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable)
        }

        XCTAssertEqual(approvalCalls, 1)
        XCTAssertEqual(env.shelfEvents, ["open", "inspect", "inspect"])
        XCTAssertTrue(env.shelfWrites.isEmpty)
        XCTAssertTrue(env.imageWrites.isEmpty)
        XCTAssertTrue(env.captionWrites.isEmpty)
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertTrue(env.copiedToClipboard.isEmpty)
    }

    func testShelfDraftApprovalStopsWhenArchiveFieldOrAttachmentsChangeDuringApproval() async throws {
        func makeDraftEnv() -> MockT3VoiceEnvironment {
            let env = MockT3VoiceEnvironment()
            env.focusedField = Self.emptyPrompt
            env.currentDocumentID = "app://t3/#/draft/A"
            env.currentDraftIDOverride = "A"
            return env
        }

        let cases: [(String, (MockT3VoiceEnvironment, NoteArchive) async -> Void, T3VoiceActionError?, NoteError?)] = [
            ("fieldID", { env, _ in env.currentFieldID = "field-other" }, .shelfFieldUnavailable, nil),
            ("nonEmpty", { env, _ in
                env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 3)
            }, .shelfFieldUnavailable, nil),
            ("frontmost", { env, _ in env.isFrontmost = false }, .shelfFieldUnavailable, nil),
            ("attachmentAdded", { env, _ in env.setAttachmentCount(1) }, .shelfFieldUnavailable, nil),
            ("attachmentUninspectable", { env, _ in env.setAttachmentCount(nil) }, .shelfFieldUnavailable, nil),
            ("archiveChanged", { _, archive in
                try? await archive.save(ClipNote(created: .distantFuture, kind: .text, source: "", caption: "Nowy wpis"))
            }, nil, .unreadable),
        ]

        for (label, mutate, expectedT3Error, expectedNoteError) in cases {
            let archive = makeShelf()
            try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 100), kind: .text, source: "", caption: "Oryginał"))
            let env = makeDraftEnv()
            do {
                _ = try await T3VoiceAction.shelfDraft(
                    from: archive,
                    newThread: false,
                    environment: env,
                    approveInsertion: { await mutate(env, archive) }
                )
                XCTFail("Expected refusal for \(label)")
            } catch {
                if let expectedT3Error {
                    XCTAssertEqual(error as? T3VoiceActionError, expectedT3Error, label)
                }
                if let expectedNoteError {
                    XCTAssertEqual(error as? NoteError, expectedNoteError, label)
                }
            }
            XCTAssertTrue(env.shelfWrites.isEmpty, label)
            XCTAssertTrue(env.imageWrites.isEmpty, label)
            XCTAssertTrue(env.captionWrites.isEmpty, label)
            XCTAssertTrue(env.pastedDrafts.isEmpty, label)
            XCTAssertTrue(env.copiedToClipboard.isEmpty, label)
        }

        // Missing concrete recipient identity refuses before even asking for approval.
        let archive = makeShelf()
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Oryginał"))
        let missingIdentityCases: [(String, (MockT3VoiceEnvironment) -> Void)] = [
            ("emptyDocumentID", { $0.currentDocumentID = "" }),
            ("nilFieldID", { $0.currentFieldID = nil }),
            ("emptyFieldID", { $0.currentFieldID = "" }),
        ]
        for (label, configure) in missingIdentityCases {
            let env = makeDraftEnv()
            configure(env)
            var approvalCalls = 0
            do {
                _ = try await T3VoiceAction.shelfDraft(
                    from: archive,
                    newThread: false,
                    environment: env,
                    approveInsertion: { approvalCalls += 1 }
                )
                XCTFail("Expected refusal for \(label)")
            } catch {
                XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable, label)
            }
            XCTAssertEqual(approvalCalls, 0, label)
            XCTAssertTrue(env.shelfWrites.isEmpty && env.copiedToClipboard.isEmpty && env.pastedDrafts.isEmpty, label)
        }
    }

    func testShelfDraftApprovalInsertsTextAndImageWithCaptionWhenRecipientUnchanged() async throws {
        let archive = makeShelf()
        let note = ClipNote(created: Date(timeIntervalSince1970: 10), kind: .text, source: "", caption: "Zatwierdzony szkic")
        try await archive.save(note)

        let textEnv = MockT3VoiceEnvironment()
        textEnv.focusedField = Self.emptyPrompt
        textEnv.currentDocumentID = "app://t3/#/draft/A"
        textEnv.currentDraftIDOverride = "A"
        var textApprovals = 0
        let textAnswer = try await T3VoiceAction.shelfDraft(
            from: archive,
            newThread: false,
            environment: textEnv,
            approveInsertion: {
                textApprovals += 1
                XCTAssertEqual(textEnv.shelfEvents, ["open", "inspect"])
            }
        )
        XCTAssertEqual(textApprovals, 1)
        XCTAssertEqual(textAnswer, "Wpis z półki jest w szkicu T3. Niczego nie wysłano.")
        XCTAssertEqual(textEnv.shelfEvents, ["open", "inspect", "inspect", "text"])
        XCTAssertEqual(textEnv.shelfWrites.map(\.text), ["Zatwierdzony szkic"])
        XCTAssertTrue(textEnv.pastedDrafts.isEmpty && textEnv.copiedToClipboard.isEmpty)

        // Image with caption also verifies recipient before and after approval.
        try await archive.save(
            ClipNote(created: Date(timeIntervalSince1970: 20), kind: .screen, source: "", caption: "Opis ekranu", hasImage: true),
            image: try syntheticJPEG()
        )
        let imgEnv = MockT3VoiceEnvironment()
        imgEnv.focusedField = Self.emptyPrompt
        imgEnv.currentDocumentID = "app://t3/#/draft/A"
        imgEnv.currentDraftIDOverride = "A"
        var imgApprovals = 0
        let imgAnswer = try await T3VoiceAction.shelfDraft(
            from: archive,
            newThread: false,
            content: .imageWithCaption,
            environment: imgEnv,
            approveInsertion: {
                imgApprovals += 1
                XCTAssertEqual(imgEnv.shelfEvents, ["open", "inspect"])
            }
        )
        XCTAssertEqual(imgApprovals, 1)
        XCTAssertEqual(imgAnswer, "Obraz i opis z półki są w szkicu T3. Niczego nie wysłano.")
        XCTAssertEqual(imgEnv.shelfEvents, ["open", "inspect", "inspect", "image", "inspect", "inspect", "caption"])
        XCTAssertEqual(imgEnv.imageWrites.count, 1)
        XCTAssertEqual(imgEnv.captionWrites.map(\.caption), ["Opis ekranu"])
        XCTAssertTrue(imgEnv.pastedDrafts.isEmpty && imgEnv.copiedToClipboard.isEmpty)
    }

    func testShelfDraftApprovalCancellationOrRefusalStopsAllEffects() async throws {
        let archive = makeShelf()
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Nie wolno wkleić"))

        let declinedEnv = MockT3VoiceEnvironment()
        declinedEnv.focusedField = Self.emptyPrompt
        declinedEnv.currentDocumentID = "app://t3/#/draft/A"
        declinedEnv.currentDraftIDOverride = "A"
        do {
            _ = try await T3VoiceAction.shelfDraft(
                from: archive,
                newThread: false,
                environment: declinedEnv,
                approveInsertion: { throw TestApprovalError.declined }
            )
            XCTFail("Declined approval must throw")
        } catch {
            XCTAssertEqual(error as? TestApprovalError, .declined)
        }
        XCTAssertEqual(declinedEnv.shelfEvents, ["open", "inspect"])
        XCTAssertTrue(declinedEnv.shelfWrites.isEmpty && declinedEnv.imageWrites.isEmpty && declinedEnv.captionWrites.isEmpty)
        XCTAssertTrue(declinedEnv.pastedDrafts.isEmpty && declinedEnv.copiedToClipboard.isEmpty)

        let cancelledEnv = MockT3VoiceEnvironment()
        cancelledEnv.focusedField = Self.emptyPrompt
        cancelledEnv.currentDocumentID = "app://t3/#/draft/A"
        cancelledEnv.currentDraftIDOverride = "A"
        let task = Task {
            try await T3VoiceAction.shelfDraft(
                from: archive,
                newThread: false,
                environment: cancelledEnv,
                approveInsertion: { withUnsafeCurrentTask { $0?.cancel() } }
            )
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled approval must stop")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(cancelledEnv.shelfEvents, ["open", "inspect"])
        XCTAssertTrue(cancelledEnv.shelfWrites.isEmpty && cancelledEnv.imageWrites.isEmpty && cancelledEnv.captionWrites.isEmpty)
        XCTAssertTrue(cancelledEnv.pastedDrafts.isEmpty && cancelledEnv.copiedToClipboard.isEmpty)
    }

    func testOpenWithApprovalInsertsDirectlyWithoutClipboardFallback() async throws {
        let env = MockT3VoiceEnvironment()
        env.focusedField = Self.emptyPrompt
        env.currentDocumentID = "app://t3/#/draft/A"
        env.currentDraftIDOverride = "A"
        env.writeOK = true
        var approvalCalls = 0

        let message = try await T3VoiceAction.open(
            draft: "  próba  ",
            environment: env,
            approveInsertion: {
                approvalCalls += 1
                XCTAssertEqual(env.shelfEvents, ["open", "inspect"])
            }
        )

        XCTAssertEqual(approvalCalls, 1)
        XCTAssertEqual(message, "Przygotowano szkic w polu promptu T3 Code (bez wysyłania).")
        XCTAssertEqual(env.newDraftCalls, 0)
        XCTAssertEqual(env.shelfEvents, ["open", "inspect", "inspect", "text"])
        XCTAssertEqual(env.shelfWrites.count, 1)
        XCTAssertEqual(env.shelfWrites.first?.text, "próba")
        XCTAssertNil(env.shelfWrites.first?.id)
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertTrue(env.copiedToClipboard.isEmpty)

        // When direct AX insertion cannot be verified, strict mode never falls back to clipboard.
        let unverifiedEnv = MockT3VoiceEnvironment()
        unverifiedEnv.focusedField = Self.emptyPrompt
        unverifiedEnv.currentDocumentID = "app://t3/#/draft/A"
        unverifiedEnv.currentDraftIDOverride = "A"
        unverifiedEnv.writeOK = false
        do {
            _ = try await T3VoiceAction.open(
                draft: "próba",
                environment: unverifiedEnv,
                approveInsertion: {}
            )
            XCTFail("Expected shelfInsertionUnverified without clipboard fallback")
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .shelfInsertionUnverified)
        }
        XCTAssertEqual(unverifiedEnv.shelfWrites.count, 1)
        XCTAssertTrue(unverifiedEnv.pastedDrafts.isEmpty)
        XCTAssertTrue(unverifiedEnv.copiedToClipboard.isEmpty)
    }

    func testOpenWithApprovalRefusesNonEmptyUnsafeOrMissingIdentityWithoutClipboardOrApproval() async {
        let cases: [(String, (MockT3VoiceEnvironment) -> Void)] = [
            ("nonEmpty", { $0.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 12) }),
            ("terminal", { $0.focusedField = .init(role: "AXTextArea", description: "Terminal input", domClasses: ["xterm-helper-textarea"], characterCount: 0) }),
            ("secure", { $0.focusedField = .init(role: "AXTextField", subrole: kAXSecureTextFieldSubrole as String, placeholder: "Prompt", characterCount: 0) }),
            ("uncertain", { $0.focusedField = .init(role: "AXGroup", isEnabled: true) }),
            ("notFrontmost", {
                $0.isFrontmost = false
                $0.waitFrontmostResult = false
            }),
            ("emptyDocumentID", { $0.currentDocumentID = "" }),
            ("nilFieldID", { $0.currentFieldID = nil }),
        ]

        for (label, configure) in cases {
            let env = MockT3VoiceEnvironment()
            env.focusedField = Self.emptyPrompt
            env.currentDocumentID = "app://t3/#/draft/A"
            env.currentDraftIDOverride = "A"
            configure(env)
            var approvalCalls = 0
            do {
                _ = try await T3VoiceAction.open(
                    draft: "próba",
                    environment: env,
                    approveInsertion: { approvalCalls += 1 }
                )
                XCTFail("Expected shelfFieldUnavailable for \(label)")
            } catch {
                XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable, label)
            }
            XCTAssertEqual(approvalCalls, 0, label)
            XCTAssertTrue(env.shelfWrites.isEmpty, label)
            XCTAssertTrue(env.pastedDrafts.isEmpty, label)
            XCTAssertTrue(env.copiedToClipboard.isEmpty, label)
        }
    }

    func testOpenWithApprovalStopsWhenRecipientChangesDuringApprovalWithoutClipboard() async {
        let cases: [(String, (MockT3VoiceEnvironment) -> Void)] = [
            ("documentChanged", {
                $0.currentDocumentID = "app://t3/#/draft/B"
                $0.currentDraftIDOverride = "B"
            }),
            ("fieldIDChanged", { $0.currentFieldID = "field-2" }),
            ("becameNonEmpty", {
                $0.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 5)
            }),
            ("lostFrontmost", { $0.isFrontmost = false }),
            ("attachmentAdded", { $0.setAttachmentCount(1) }),
        ]

        for (label, mutate) in cases {
            let env = MockT3VoiceEnvironment()
            env.focusedField = Self.emptyPrompt
            env.currentDocumentID = "app://t3/#/draft/A"
            env.currentDraftIDOverride = "A"
            do {
                _ = try await T3VoiceAction.open(
                    draft: "próba",
                    environment: env,
                    approveInsertion: { mutate(env) }
                )
                XCTFail("Expected shelfFieldUnavailable for \(label)")
            } catch {
                XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable, label)
            }
            XCTAssertEqual(env.shelfEvents, ["open", "inspect", "inspect"], label)
            XCTAssertTrue(env.shelfWrites.isEmpty, label)
            XCTAssertTrue(env.pastedDrafts.isEmpty, label)
            XCTAssertTrue(env.copiedToClipboard.isEmpty, label)
        }
    }

    func testOpenWithApprovalRefusesNonShelfEnvironmentBeforeOpeningT3() async throws {
        let env = VoiceOnlyT3Environment()
        var approvalCalls = 0
        do {
            _ = try await T3VoiceAction.open(
                draft: "próba",
                environment: env,
                approveInsertion: { approvalCalls += 1 }
            )
            XCTFail("Non-shelf environment must be refused in strict approval mode")
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable)
        }
        XCTAssertEqual(approvalCalls, 0)
        XCTAssertEqual(env.openCalls, 0)
        XCTAssertEqual(env.inspectCalls, 0)
        XCTAssertTrue(env.pastedDrafts.isEmpty)
        XCTAssertTrue(env.copiedToClipboard.isEmpty)

        // When already cancelled, cancellation takes precedence.
        let cancelledTask = Task {
            try await T3VoiceAction.open(
                draft: "próba",
                environment: env,
                approveInsertion: { approvalCalls += 1 }
            )
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(env.openCalls, 0)
        XCTAssertEqual(approvalCalls, 0)

        // Without draft text, activation still works without calling approveInsertion.
        let openOnly = try await T3VoiceAction.open(
            draft: nil,
            environment: env,
            approveInsertion: { approvalCalls += 1 }
        )
        XCTAssertEqual(openOnly, "Otwarto T3 Code (Beta).")
        XCTAssertEqual(env.openCalls, 1)
        XCTAssertEqual(approvalCalls, 0)
        XCTAssertTrue(env.pastedDrafts.isEmpty && env.copiedToClipboard.isEmpty)
    }

    func testOpenWithApprovalCancellationOrRefusalStopsAllEffects() async {
        let declinedEnv = MockT3VoiceEnvironment()
        declinedEnv.focusedField = Self.emptyPrompt
        declinedEnv.currentDocumentID = "app://t3/#/draft/A"
        declinedEnv.currentDraftIDOverride = "A"
        do {
            _ = try await T3VoiceAction.open(
                draft: "próba",
                environment: declinedEnv,
                approveInsertion: { throw TestApprovalError.declined }
            )
            XCTFail("Expected declined error")
        } catch {
            XCTAssertEqual(error as? TestApprovalError, .declined)
        }
        XCTAssertEqual(declinedEnv.shelfEvents, ["open", "inspect"])
        XCTAssertTrue(declinedEnv.shelfWrites.isEmpty && declinedEnv.pastedDrafts.isEmpty && declinedEnv.copiedToClipboard.isEmpty)

        let cancelledEnv = MockT3VoiceEnvironment()
        cancelledEnv.focusedField = Self.emptyPrompt
        cancelledEnv.currentDocumentID = "app://t3/#/draft/A"
        cancelledEnv.currentDraftIDOverride = "A"
        let task = Task {
            try await T3VoiceAction.open(
                draft: "próba",
                environment: cancelledEnv,
                approveInsertion: { withUnsafeCurrentTask { $0?.cancel() } }
            )
        }
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(cancelledEnv.shelfEvents, ["open", "inspect"])
        XCTAssertTrue(cancelledEnv.shelfWrites.isEmpty && cancelledEnv.pastedDrafts.isEmpty && cancelledEnv.copiedToClipboard.isEmpty)
    }

    // MARK: - Preview 5: Active-T3-Only Shortened Commands

    func testActiveT3OnlyRefusesBeforeReadingArchiveAndNeverLaunchesOrActivates() async throws {
        // Deliberately point at an unreadable/empty archive path to prove archive is never read when T3 is absent.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hg-unreadable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let badFolder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: badFolder, withIntermediateDirectories: true)
        try Data([0xff]).write(to: badFolder.appendingPathComponent("note.json"))
        let archive = NoteArchive(root: root)

        let shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail("No capture"); return .init() }
        defer { shelf.closeWindowForTesting() }

        let scenarios: [(String, (MockT3VoiceEnvironment) -> Void)] = [
            ("notActive", { $0.activeT3Available = false }),
            ("notFrontmost", { $0.isFrontmost = false }),
            ("nonEmpty", { $0.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 3) }),
            ("terminal", { $0.focusedField = .init(role: "AXTextArea", description: "Terminal input", domClasses: ["xterm-helper-textarea"], characterCount: 0) }),
            ("existingAttachmentForImage", { $0.initialAttachmentCount = 1 }),
            ("nilAttachmentForImage", { $0.initialAttachmentCount = nil }),
            ("missingIdentityWithApproval", { $0.currentDocumentID = "" }),
        ]

        for (label, configure) in scenarios {
            let env = MockT3VoiceEnvironment()
            env.focusedField = Self.emptyPrompt
            env.currentDocumentID = "app://t3/#/draft/A"
            env.currentDraftIDOverride = "A"
            configure(env)
            var approvalCalls = 0
            do {
                _ = try await shelf.perform(
                    .draftT3(newThread: false, position: 2, content: .imageWithCaption, scope: .images, activeT3Only: true),
                    t3: env,
                    approve: { _ in approvalCalls += 1 }
                )
                XCTFail("Expected shelfFieldUnavailable before archive read for \(label)")
            } catch {
                XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable, label)
            }
            XCTAssertEqual(env.openCalls, 0, label)
            XCTAssertEqual(env.newDraftCalls, 0, label)
            XCTAssertEqual(approvalCalls, 0, label)
            XCTAssertTrue(env.shelfWrites.isEmpty && env.imageWrites.isEmpty && env.captionWrites.isEmpty, label)
            XCTAssertTrue(env.pastedDrafts.isEmpty && env.copiedToClipboard.isEmpty, label)
        }
    }

    func testActiveT3OnlyReverifiesPIDRecipientAndArchiveAfterApproval() async throws {
        let archive = makeShelf()
        let jpegA = try syntheticJPEG(width: 40, height: 30, color: .systemBlue)
        let jpegC = try syntheticJPEG(width: 56, height: 36, color: .systemGreen)
        let a = ClipNote(created: Date(timeIntervalSince1970: 300), kind: .screen, source: "", caption: "Opis A", hasImage: true)
        let b = ClipNote(created: Date(timeIntervalSince1970: 200), kind: .text, source: "", caption: "Tekst B")
        let c = ClipNote(created: Date(timeIntervalSince1970: 100), kind: .screen, source: "", caption: "Opis C", hasImage: true)
        try await archive.save(c, image: jpegC)
        try await archive.save(b)
        try await archive.save(a, image: jpegA)
        let expectedPNG = try XCTUnwrap(NSBitmapImageRep(data: jpegC)?.representation(using: .png, properties: [:]))

        let shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail(); return .init() }
        defer { shelf.closeWindowForTesting() }

        // PID changed during approval -> refuses without writing, opening or touching clipboard.
        let pidChanged = MockT3VoiceEnvironment()
        pidChanged.focusedField = Self.emptyPrompt
        pidChanged.currentDocumentID = "app://t3/#/draft/A"
        pidChanged.currentDraftIDOverride = "A"
        var pidQuestions: [String] = []
        do {
            _ = try await shelf.perform(
                .draftT3(newThread: false, position: 2, content: .imageWithCaption, scope: .images, activeT3Only: true),
                t3: pidChanged,
                approve: { q in
                    pidQuestions.append(q)
                    pidChanged.pid = 9999
                }
            )
            XCTFail("PID change during approval must stop insertion")
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable)
        }
        XCTAssertEqual(pidQuestions.count, 1)
        XCTAssertTrue(try XCTUnwrap(pidQuestions.first).contains("3 (screen nr 2)"))
        XCTAssertEqual(pidChanged.openCalls, 0)
        XCTAssertEqual(pidChanged.newDraftCalls, 0)
        XCTAssertTrue(pidChanged.imageWrites.isEmpty && pidChanged.captionWrites.isEmpty && pidChanged.copiedToClipboard.isEmpty)

        // New entry inserted during approval shifts global & type position -> refuses.
        let shifted = MockT3VoiceEnvironment()
        shifted.focusedField = Self.emptyPrompt
        shifted.currentDocumentID = "app://t3/#/draft/A"
        shifted.currentDraftIDOverride = "A"
        do {
            _ = try await shelf.perform(
                .draftT3(newThread: false, position: 2, content: .imageWithCaption, scope: .images, activeT3Only: true),
                t3: shifted,
                approve: { _ in
                    try? await archive.save(ClipNote(created: Date(timeIntervalSince1970: 400), kind: .screen, source: "", caption: "Nowy", hasImage: true),
                                            image: jpegA)
                }
            )
            XCTFail("Archive shift during approval must stop insertion")
        } catch {
            XCTAssertEqual(error as? NoteError, .unreadable)
        }
        XCTAssertEqual(shifted.openCalls, 0)
        XCTAssertTrue(shifted.imageWrites.isEmpty && shifted.captionWrites.isEmpty)

        // Happy path on fresh archive: attaches exact PNG and exact caption without open/newDraft.
        let freshArchive = makeShelf()
        try await freshArchive.save(c, image: jpegC)
        try await freshArchive.save(b)
        try await freshArchive.save(a, image: jpegA)
        let freshShelf = NoteShelf(archive: freshArchive, offscreen: true) { _ in XCTFail(); return .init() }
        let okEnv = MockT3VoiceEnvironment()
        okEnv.focusedField = Self.emptyPrompt
        okEnv.currentDocumentID = "app://t3/#/draft/A"
        okEnv.currentDraftIDOverride = "A"
        var okQuestions: [String] = []
        let msg = try await freshShelf.perform(
            .draftT3(newThread: false, position: 2, content: .imageWithCaption, scope: .images, activeT3Only: true),
            t3: okEnv,
            approve: { q in okQuestions.append(q) }
        )
        XCTAssertEqual(msg, "Obraz i opis z półki są w szkicu T3. Niczego nie wysłano.")
        XCTAssertEqual(okQuestions.count, 1)
        XCTAssertEqual(okEnv.openCalls, 0)
        XCTAssertEqual(okEnv.newDraftCalls, 0)
        XCTAssertEqual(okEnv.shelfEvents, ["active", "inspect", "image", "inspect", "inspect", "caption"])
        XCTAssertEqual(okEnv.imageWrites.map(\.png), [expectedPNG])
        XCTAssertEqual(okEnv.captionWrites.map(\.caption), ["Opis C"])
        XCTAssertTrue(okEnv.shelfWrites.isEmpty && okEnv.pastedDrafts.isEmpty && okEnv.copiedToClipboard.isEmpty)
    }

    func testEditBetweenLastArchiveCheckAndWritePreventsStaleInsertion() async throws {
        for phase in ["text", "image", "caption"] {
            let archive = makeShelf()
            let image = phase != "text"
            let note = ClipNote(kind: image ? .screen : .text, source: "", caption: "Original", hasImage: image)
            try await archive.save(note, image: image ? syntheticJPEG() : nil)
            let env = MockT3VoiceEnvironment()
            env.focusedField = Self.emptyPrompt
            env.beforeWrite = { step in
                guard step == phase else { return }
                var changed = note
                changed.caption = "Updated"
                do { try await archive.save(changed) } catch { XCTFail("Could not edit note") }
            }
            do {
                _ = try await T3VoiceAction.shelfDraft(from: archive, newThread: false,
                                                       content: image ? .imageWithCaption : .text, environment: env)
                XCTFail("Stale insertion succeeded")
            } catch {
                if phase == "caption" { XCTAssertEqual(error as? T3VoiceActionError, .imageAttachedCaptionSkipped) }
                if phase == "image" { XCTAssertEqual(error as? NoteError, .unreadable) }
                if phase == "text" { XCTAssertEqual(error as? T3VoiceActionError, .shelfInsertionUnverified) }
            }
            XCTAssertEqual(env.imageWrites.count, phase == "caption" ? 1 : 0)
            XCTAssertTrue(env.captionWrites.isEmpty && env.shelfWrites.isEmpty)
        }
    }

    func testArchiveChangesDuringFinalRecipientReadStopImageAndCaption() async throws {
        for changeAt in [1, 3] {
            let archive = makeShelf()
            let note = ClipNote(kind: .screen, source: "", caption: "Original", hasImage: true)
            try await archive.save(note, image: syntheticJPEG())
            let shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail(); return .init() }
            let env = MockT3VoiceEnvironment()
            env.focusedField = Self.emptyPrompt
            env.onInspect = { call in
                guard call == changeAt else { return }
                var edited = note
                edited.caption = "Updated"
                do { try await archive.save(edited) } catch { XCTFail("Could not edit synthetic note") }
            }
            do {
                _ = try await shelf.perform(.draftT3(newThread: false, position: 1, content: .imageWithCaption,
                                                      scope: .images, activeT3Only: true), t3: env)
                XCTFail("Expected a stale entry to stop the transfer")
            } catch {
                if changeAt == 1 { XCTAssertEqual(error as? NoteError, .unreadable) }
                else { XCTAssertEqual(error as? T3VoiceActionError, .imageAttachedCaptionSkipped) }
            }
            XCTAssertEqual(env.imageWrites.count, changeAt == 1 ? 0 : 1)
            XCTAssertTrue(env.captionWrites.isEmpty)
            XCTAssertEqual(env.openCalls, 0)
        }
    }

    func testActiveT3OnlyRejectsEntryResolvingToImageWhenAttachmentCountIsNil() async throws {
        let archive = makeShelf()
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 100), kind: .screen, source: "", caption: "Screen 1", hasImage: true),
                               image: try syntheticJPEG())
        let shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail(); return .init() }
        let env = MockT3VoiceEnvironment()
        env.focusedField = Self.emptyPrompt
        env.currentDocumentID = "app://t3/#/draft/A"
        env.currentDraftIDOverride = "A"
        env.initialAttachmentCount = nil
        var approvalCalls = 0
        do {
            _ = try await shelf.perform(
                .draftT3(newThread: false, position: 1, content: .entry, scope: .all, activeT3Only: true),
                t3: env,
                approve: { _ in approvalCalls += 1 }
            )
            XCTFail("Image entry with uninspectable attachments must be refused before approval")
        } catch {
            XCTAssertEqual(error as? T3VoiceActionError, .shelfFieldUnavailable)
        }
        XCTAssertEqual(approvalCalls, 0)
        XCTAssertEqual(env.openCalls, 0)
        XCTAssertTrue(env.imageWrites.isEmpty && env.shelfWrites.isEmpty)
    }
}

/// A late answer the test releases by hand, shared by the cancellation tests (also `NoteShelfTests`).
/// Like a slow system call it ignores cancellation of the task waiting for it. Both waits are bounded
/// polls, so a test whose code never reaches the reply fails instead of hanging, and nothing stays parked.
@MainActor
final class DeferredTestReply {
    private(set) var entered = false
    private var released = false
    private let limit: Duration

    init(limit: Duration = .seconds(5)) { self.limit = limit }

    /// Called by the stand-in: marks the entry, then holds the answer until `release()` or the limit.
    func wait() async {
        entered = true
        let deadline = ContinuousClock.now + limit
        while !released, ContinuousClock.now < deadline {
            // A cancelled task's sleep returns at once, so yield to let the test run `release()`.
            if Task.isCancelled {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    /// Called by the test: true once the code under test has reached `wait()`, false after the limit.
    func untilEntered() async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !entered, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        return entered
    }

    func release() {
        released = true
    }
}

@MainActor
final class MockT3VoiceEnvironment: T3ShelfEnvironment {
    var activeT3Available = true
    var activeRecipientCalls = 0
    var newDraftID: String? = "fresh"
    var newDraftCalls = 0
    var writeOK = true
    var initialAttachmentCount: Int? = 0
    var afterImageAttachmentCount: Int? = 1
    var captionResult: T3ShelfCaptionResult = .verified
    var currentDocumentID: String?
    /// The document can't be read. `currentDocumentID == nil` stands for the default one instead.
    var documentIsUnreadable = false
    /// Clicks, key presses and scrolls so far. It never changes by itself.
    var userInputs: UInt32 = 0
    var currentFieldID: String? = "field-1"
    var currentWindowNumber: Int? = 1
    var currentDraftIDOverride: String?
    var imageWrites: [(png: Data, id: String?)] = []
    var captionWrites: [(caption: String, id: String?)] = []
    var shelfEvents: [String] = []
    var shelfWrites: [(text: String, id: String?)] = []
    /// Runs at the start of every look at the active T3, with its number from 1.
    var onActiveRead: ((Int) -> Void)?
    var onNewDraft: (() async -> Void)?
    var onInspect: ((Int) async -> Void)?
    var onAfterImage: (() async -> Void)?
    var beforeWrite: ((String) async -> Void)?

    private var attachmentCount: Int? = 0
    private var inspectRecipientCalls = 0

    func setAttachmentCount(_ count: Int?) {
        attachmentCount = count
    }

    func activeT3Recipient() -> T3ShelfRecipient? {
        shelfEvents.append("active")
        activeRecipientCalls += 1
        onActiveRead?(activeRecipientCalls)
        guard activeT3Available, isFrontmost else { return nil }
        attachmentCount = initialAttachmentCount
        inspectRecipientCalls = 0
        return recipient(draftID: nil)
    }

    func userInputCount() -> UInt32 { userInputs }

    func openNewDraft(pid: pid_t) async -> String? {
        shelfEvents.append("newDraft")
        newDraftCalls += 1
        await onNewDraft?()
        return newDraftID
    }

    func inspectShelfRecipient(pid: pid_t, draftID: String?) async -> T3ShelfRecipient? {
        inspectRecipientCalls += 1
        shelfEvents.append("inspect")
        inspectCalls += 1
        await inspectGate?.wait()
        await onInspect?(inspectRecipientCalls)
        return recipient(draftID: draftID)
    }

    private func recipient(draftID: String?) -> T3ShelfRecipient {
        let docID = currentDocumentID ?? draftID.map { "app://t3/#/draft/\($0)" } ?? "app://t3/#/thread/existing"
        return T3ShelfRecipient(
            pid: self.pid,
            isFrontmost: isFrontmost,
            draftID: currentDraftIDOverride ?? draftID,
            documentID: documentIsUnreadable ? nil : docID,
            fieldID: currentFieldID,
            field: focusedField,
            attachmentCount: attachmentCount,
            windowNumber: currentWindowNumber
        )
    }

    func insertShelfImage(_ png: Data, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion) async throws -> Bool {
        await beforeWrite?("image")
        guard insertion.perform({
            shelfEvents.append("image")
            imageWrites.append((png, draftID))
            return true
        }) else { throw NoteError.unreadable }
        if writeOK {
            attachmentCount = afterImageAttachmentCount
        }
        await onAfterImage?()
        return writeOK
    }

    func insertShelfCaption(_ caption: String, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion) async -> T3ShelfCaptionResult {
        await beforeWrite?("caption")
        guard insertion.perform({
            shelfEvents.append("caption")
            captionWrites.append((caption, draftID))
            return true
        }) else { return .targetChanged }
        return captionResult
    }

    func insertShelfText(_ text: String, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion?) async -> Bool {
        await beforeWrite?("text")
        let write = {
            self.shelfEvents.append("text")
            self.shelfWrites.append((text, draftID))
            return self.writeOK
        }
        return insertion?.perform(write) ?? write()
    }

    var openError: Error?
    var pid: pid_t = 4242
    var isFrontmost = true
    var waitFrontmostResult = true
    var focusedField: T3FocusedFieldMetadata?
    var pasteResult = false
    var copyResult = true
    var openGate: DeferredTestReply?
    var waitGate: DeferredTestReply?
    var inspectGate: DeferredTestReply?
    var pasteGate: DeferredTestReply?

    private(set) var openCalls = 0
    private(set) var inspectCalls = 0
    private(set) var pastedDrafts: [String] = []
    private(set) var copiedToClipboard: [String] = []

    func openOrActivateT3() async throws -> (pid: pid_t, isFrontmost: Bool) {
        shelfEvents.append("open")
        openCalls += 1
        attachmentCount = initialAttachmentCount
        inspectRecipientCalls = 0
        await openGate?.wait()
        if let openError { throw openError }
        return (pid, isFrontmost)
    }

    func waitUntilFrontmost(pid: pid_t, timeout: TimeInterval) async -> Bool {
        await waitGate?.wait()
        return waitFrontmostResult
    }

    func inspectFocusedField(pid: pid_t) async -> T3FocusedFieldMetadata? {
        inspectCalls += 1
        await inspectGate?.wait()
        return focusedField
    }

    func pasteIntoConfirmedEmptyPrompt(_ draft: String, pid: pid_t) async -> Bool {
        pastedDrafts.append(draft)
        await pasteGate?.wait()
        return pasteResult
    }

    func copyToClipboard(_ text: String) -> Bool {
        copiedToClipboard.append(text)
        return copyResult
    }
}

@MainActor
private final class VoiceOnlyT3Environment: T3VoiceEnvironment {
    private(set) var openCalls = 0
    private(set) var inspectCalls = 0
    private(set) var pastedDrafts: [String] = []
    private(set) var copiedToClipboard: [String] = []

    func openOrActivateT3() async throws -> (pid: pid_t, isFrontmost: Bool) {
        openCalls += 1
        return (4242, true)
    }

    func waitUntilFrontmost(pid: pid_t, timeout: TimeInterval) async -> Bool {
        true
    }

    func inspectFocusedField(pid: pid_t) async -> T3FocusedFieldMetadata? {
        inspectCalls += 1
        return T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
    }

    func pasteIntoConfirmedEmptyPrompt(_ draft: String, pid: pid_t) async -> Bool {
        pastedDrafts.append(draft)
        return true
    }

    func copyToClipboard(_ text: String) -> Bool {
        copiedToClipboard.append(text)
        return true
    }
}
