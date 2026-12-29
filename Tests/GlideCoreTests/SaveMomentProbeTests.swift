import AppKit
import XCTest

/// Ticket 10 of Preview 11. Measures when a field of a local form leaves the computer and when it is saved, and what of
/// that can be told from outside. A result here says nothing about the real YouTube Studio.
@MainActor
final class SaveMomentProbeTests: XCTestCase {
    /// Made-up texts that are easy to find in a request, and must never reach the report.
    private static let title = "Zmyślony tytuł próby 7781"
    private static let tag = "zmyslony-tag-7782"
    private static let variants = ["existing", "existingEager", "draft", "twinManual", "twinSilent", "twinSignal"]
    private static let languages = ["pl", "en"]

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("save-moment-\(UUID().uuidString)")

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: The measurement

    /// One field on a fresh form: edit, a minute with the field still active, leave it, three minutes, Save by hand.
    private func measure(_ field: ProbeField, variant: String, language: String, refusesSaves: Bool = false)
        async throws -> (fingerprint: Set<String>, result: ProbeMeasurement) {
        let form = SaveMomentForm()
        defer { form.close() }
        form.refusesSaves = refusesSaves
        try await form.open(.init(variant: variant, language: language))
        let before = try await form.view()
        XCTAssertNotNil(before.control(for: field), "\(variant) \(language) \(field)")

        var sent: Data
        switch field {
        case .title:
            sent = Data(Self.title.utf8)
            try await form.enterTitle(Self.title)
        case .tags:
            sent = Data(Self.tag.utf8)
            try await form.enterTag(Self.tag)
        case .thumbnail:
            sent = try image(.png)
            form.file = try write(sent, "copy.png")
            try await form.pickThumbnail()
        }
        try await form.advance(seconds: 60)
        try await form.leave(field)
        try await form.advance(seconds: 180)
        let edited = try await form.view()
        _ = try await form.saveByHand()
        let saved = try await form.view()

        let left = form.requests.first { $0.body.range(of: sent) != nil }
        let accepted = form.requests.first { request in
            guard request.path == "/api/save", request.accepted,
                  let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let fields = body["fields"] as? [String: Any] else { return false }
            return fields[field.rawValue] != nil
        }
        let read = try await form.reads().first
        return (before.fingerprint, ProbeMeasurement(
            field: field, left: form.moment(of: left), saved: form.moment(of: accepted),
            read: field == .thumbnail ? read.map(form.moment(of:)) ?? .notSeen : nil,
            changesBeforeSave: edited.changes(since: before), changesAfterSave: saved.changes(since: edited)))
    }

    func testEveryFieldOfEveryFormInBothLanguages() async throws {
        var rows: [(variant: String, language: String, fingerprint: Set<String>, result: ProbeMeasurement)] = []
        for variant in Self.variants {
            for language in Self.languages {
                for field in ProbeField.allCases {
                    let (fingerprint, result) = try await measure(field, variant: variant, language: language)
                    rows.append((variant, language, fingerprint, result))
                }
            }
        }
        let catalogue = ProbeCatalogue(entries: rows.map {
            .init(fingerprint: $0.fingerprint, evidence: .localForm, measurement: $0.result)
        })

        // What the form is built to do, so that the measurement itself is checked.
        typealias Moments = (left: ProbeMoment, saved: ProbeMoment, read: ProbeMoment?)
        let save = ProbeMoment.onManualSave
        let expected: [String: [ProbeField: Moments]] = [
            "existing": [.title: (save, save, nil), .tags: (save, save, nil), .thumbnail: (save, save, save)],
            "existingEager": [.title: (.onChange, save, nil), .tags: (save, save, nil), .thumbnail: (.onChange, save, .onChange)],
            "draft": [.title: (.afterChange(seconds: 1), .afterChange(seconds: 1), nil), .tags: (.onLeave, .onLeave, nil),
                      .thumbnail: (.onChange, .onChange, .onChange)],
            "twinManual": [.title: (save, save, nil), .tags: (save, save, nil), .thumbnail: (save, save, save)],
            "twinSilent": [.title: (.afterChange(seconds: 20), .afterChange(seconds: 20), nil),
                           .tags: (.afterChange(seconds: 20), .afterChange(seconds: 20), nil),
                           .thumbnail: (.afterChange(seconds: 20), .afterChange(seconds: 20), .afterChange(seconds: 20))],
            "twinSignal": [.title: (.onLeave, .onLeave, nil), .tags: (.onLeave, .onLeave, nil),
                           .thumbnail: (.onChange, .onChange, .onChange)],
        ]
        // What can be told from outside before the first edit. The three twins look the same, so all of them are unknown.
        let verdicts: [String: ProbeSaveMode] = [
            "existing": .manual, "existingEager": .manual, "draft": .automatic,
            "twinManual": .unknown, "twinSilent": .unknown, "twinSignal": .unknown,
        ]
        for row in rows {
            let name = "\(row.variant) \(row.language) \(row.result.field)"
            let want = try XCTUnwrap(expected[row.variant]?[row.result.field], name)
            XCTAssertEqual(row.result.left, want.left, name)
            XCTAssertEqual(row.result.saved, want.saved, name)
            XCTAssertEqual(row.result.read, want.read, name)
            XCTAssertEqual(catalogue.mode(of: row.result.field, on: row.fingerprint, accepting: [.localForm]), verdicts[row.variant], name)
            // Nothing was measured in the real Studio, so no field of any form may be filled there.
            XCTAssertEqual(catalogue.mode(of: row.result.field, on: row.fingerprint, accepting: [.realStudio]), .unknown, name)
            // Saves by hand and the silent twin change only what is expected; the ones with a sign stop the work.
            let silent = ["existing", "existingEager", "twinManual", "twinSilent"].contains(row.variant)
            XCTAssertEqual(ProbeChange.mayGoOn(after: row.result.changesBeforeSave, of: row.result.field), silent, name)
            XCTAssertEqual(row.result.changesBeforeSave.contains(.saved), !silent, name)
            if silent {
                XCTAssertEqual(row.result.changesBeforeSave, ProbeChange.expectedAfterEdit[row.result.field], name)
                XCTAssertEqual(row.result.changesAfterSave, [.saved, .saveDisabled, .undoDisabled], name)
            }
        }
        XCTAssertEqual(Set(rows.filter { $0.language == "pl" }.map(\.fingerprint)).count, 4, "four looks for six forms")
        XCTAssertEqual(Set(rows.map(\.fingerprint)).count, 8, "each language is its own look")

        publish(rows.map { row in
            let result = row.result
            func list(_ changes: Set<ProbeChange>) -> String {
                ProbeChange.allCases.filter(changes.contains).map(\.rawValue).joined(separator: ", ")
            }
            let verdict = catalogue.mode(of: result.field, on: row.fingerprint, accepting: [.localForm]).rawValue
            return "| \(row.variant) | \(row.language) | \(result.field.rawValue) | \(result.left.words) | \(result.read?.words ?? "-") "
                + "| \(result.saved.words) | \(result.mode.rawValue) | \(verdict) | \(list(result.changesBeforeSave)) |"
        })
    }

    /// Prints the table to the test log, the source of the report.
    private func publish(_ rows: [String]) {
        let table = (["| Formularz | Język | Pole | Dane wychodzą | Odczyt pliku | Zapis | Tryb zmierzony "
                          + "| Tryb widoczny z zewnątrz | Zmiany widoku przed „Zapisz” |",
                      "|---|---|---|---|---|---|---|---|---|"] + rows).joined(separator: "\n")
        for secret in [Self.title, Self.tag, "FILM_", "testowy A", "copy.png", folder.path, SaveMomentForm.scheme] {
            XCTAssertFalse(table.contains(secret), "the report has only cleaned features")
        }
        print("SAVE-MOMENT TABLE\n\(table)")
    }

    // MARK: Refusals and errors

    func testARefusedSaveProvesNothingAndIsNotReadAsSaved() async throws {
        for language in Self.languages {
            for field in ProbeField.allCases {
                let (fingerprint, result) = try await measure(field, variant: "existing", language: language, refusesSaves: true)
                XCTAssertEqual(result.left, .onManualSave, "the data left all the same")
                XCTAssertEqual(result.saved, .notSeen)
                XCTAssertEqual(result.mode, .unknown)
                XCTAssertEqual(result.changesAfterSave, [.notSaved], "„Nie zapisano” has „zapisano” in it")
                let catalogue = ProbeCatalogue(entries: [.init(fingerprint: fingerprint, evidence: .localForm, measurement: result)])
                XCTAssertEqual(catalogue.mode(of: field, on: fingerprint, accepting: [.localForm]), .unknown)
            }
        }
    }

    func testAFormNobodyMeasuredIsUnknown() async throws {
        let (fingerprint, result) = try await measure(.title, variant: "existing", language: "pl")
        var catalogue = ProbeCatalogue(entries: [.init(fingerprint: fingerprint, evidence: .localForm, measurement: result)])
        XCTAssertEqual(catalogue.mode(of: .title, on: fingerprint, accepting: [.localForm]), .manual)
        XCTAssertEqual(catalogue.mode(of: .title, on: fingerprint.union(["Nowa sekcja|button||Zapisz|on"]), accepting: [.localForm]), .unknown)
        XCTAssertEqual(catalogue.mode(of: .tags, on: fingerprint, accepting: [.localForm]), .unknown, "a field of its own")
        let other = SaveMomentForm()
        defer { other.close() }
        try await other.open(.init(language: "en"))
        let english = try await other.view().fingerprint
        XCTAssertEqual(catalogue.mode(of: .title, on: english, accepting: [.localForm]), .unknown, "a language of its own")
        let (_, refused) = try await measure(.title, variant: "existing", language: "pl", refusesSaves: true)
        catalogue.entries.append(.init(fingerprint: fingerprint, evidence: .localForm, measurement: refused))
        XCTAssertEqual(catalogue.mode(of: .title, on: fingerprint, accepting: [.localForm]), .unknown)
    }

    func testThreeFieldsAndTwoTagsSaveNothingBeforeSave() async throws {
        let form = SaveMomentForm()
        defer { form.close() }
        try await form.open(.init())
        try await form.enterTitle(Self.title)
        try await form.leave(.title)
        try await form.enterTag(Self.tag)
        try await form.enterTag(Self.tag + "-2")
        try await form.leave(.tags)
        form.file = try write(image(.png), "copy.png")
        try await form.pickThumbnail()
        try await form.advance(seconds: 180)
        XCTAssertEqual(form.requests.count, 0)
        let hadButton = try await form.saveByHand()
        XCTAssertTrue(hadButton)
        XCTAssertEqual(form.requests.map(\.path), ["/api/file", "/api/save"])
    }

    /// The form gave no sign of its own mode; the first saved field gives it away, and the second one is not touched.
    func testASaveSignAfterTheFirstFieldStopsBeforeTheSecond() async throws {
        let form = SaveMomentForm()
        defer { form.close() }
        try await form.open(.init(variant: "twinSignal"))
        let before = try await form.view()
        try await form.enterTitle(Self.title)
        let edited = try await form.view()
        XCTAssertTrue(ProbeChange.mayGoOn(after: edited.changes(since: before), of: .title))
        try await form.leave(.title)
        let left = try await form.view()
        XCTAssertTrue(left.changes(since: before).contains(.saved))
        XCTAssertFalse(ProbeChange.mayGoOn(after: left.changes(since: before), of: .title))
        XCTAssertEqual(form.requests.count, 1, "only the title may have been saved")
    }

    func testAnUnexpectedChangeStops() {
        func view(_ elements: [ProbeElement]) -> ProbeView { ProbeView(scheme: "x", path: "/video/A/edit", elements: elements) }
        func element(_ role: String, _ name: String, text: String = "") -> ProbeElement {
            ProbeElement(section: "Zapis", role: role, type: "", name: name, enabled: true, text: text)
        }
        let before = view([element("status", "Stan zapisu"), element("button", "Dalej")])
        let changed: [(String, ProbeView)] = [
            ("new section", view(before.elements + [element("heading", "Nowa sekcja")])),
            ("gone", view([element("status", "Stan zapisu")])),
            ("unknown state", view([element("status", "Stan zapisu", text: "Przetwarzanie"), element("button", "Dalej")])),
            ("another film", ProbeView(scheme: "x", path: "/video/B/edit", elements: before.elements)),
        ]
        for (name, after) in changed {
            XCTAssertEqual(after.changes(since: before), [.other], name)
            for field in ProbeField.allCases { XCTAssertFalse(ProbeChange.mayGoOn(after: [.other], of: field)) }
        }
        XCTAssertEqual(before.changes(since: before), [])
    }

    // MARK: Labels, film and channel

    func testLabelsAreMatchedWholeAndOnlyOnce() async throws {
        for language in Self.languages {
            let form = SaveMomentForm()
            defer { form.close() }
            try await form.open(.init(language: language))
            let view = try await form.view()
            // „Tytuł playlisty” / “Playlist title” is on the form as well.
            XCTAssertEqual(view.control(for: .title)?.role, "textbox")
            XCTAssertEqual(view.control(for: .tags)?.role, "textbox")
            XCTAssertEqual(view.control(for: .thumbnail)?.role, "button")
            let two = SaveMomentForm()
            defer { two.close() }
            try await two.open(.init(language: language, duplicate: true))
            let doubled = try await two.view()
            XCTAssertNil(doubled.control(for: .title), "two titles: the user's turn")
            XCTAssertNotNil(doubled.control(for: .tags))
        }
        XCTAssertTrue(ProbeLabels.matches("  COFNIJ\u{00a0} zmiany ", ProbeLabels.undo))
        XCTAssertTrue(ProbeLabels.matches("Podgla\u{0328}d miniatury", ProbeLabels.preview))
        XCTAssertFalse(ProbeLabels.matches("Zapisz i opublikuj", ProbeLabels.save))
    }

    func testFilmAndChannelAlsoWithThePanelFolded() async throws {
        for language in Self.languages {
            func identity(_ options: SaveMomentForm.Options) async throws -> ProbeIdentity {
                var options = options
                options.language = language
                let form = SaveMomentForm()
                defer { form.close() }
                try await form.open(options)
                return try await form.view().identity
            }
            let known = ProbeIdentity.known(film: "FILM_A", channel: "Kanał testowy A")
            let open = try await identity(.init())
            XCTAssertEqual(open, known)
            let account = try await identity(.init(panel: "account"))
            XCTAssertEqual(account, known, "folded, with the channel on the account button")
            let folded = try await identity(.init(panel: "collapsed"))
            XCTAssertEqual(folded, .missingChannel, "the address alone names only the film")
            let blank = try await identity(.init(panel: "account", channel: "  "))
            XCTAssertEqual(blank, .missingChannel)
            let otherFilm = try await identity(.init(film: "FILM_B"))
            XCTAssertNotEqual(otherFilm, known, "the same title, another film")
            let otherChannel = try await identity(.init(channel: "Kanał testowy B"))
            XCTAssertNotEqual(otherChannel, known)
            let conflict = try await identity(.init(panelFilm: "FILM_B"))
            XCTAssertEqual(conflict, .conflict, "the address and the panel disagree")
        }
    }

    // MARK: The file sheet

    func testTheSheetOfTheFormComesFromTheRightPageAndCancellingChangesNothing() async throws {
        let form = SaveMomentForm()
        defer { form.close() }
        try await form.open(.init())
        let before = try await form.view()
        try await form.pickThumbnail()
        try await form.advance(seconds: 180)
        XCTAssertEqual(form.sheetRequests.map { $0?.path }, ["/video/FILM_A/edit"])
        let after = try await form.view()
        XCTAssertEqual(after.changes(since: before), [])
        let reads = try await form.reads()
        XCTAssertEqual(reads.count, 0)
        XCTAssertEqual(form.requests.count, 0)
    }

    /// Only the rule, on made-up facts. Whether macOS lets them be read for a real sheet is not measured.
    func testASheetGetsTheFileOnlyWhenEveryFactIsKnown() {
        let good = ProbeSheet(owner: .sameProcess, parentIsOurWindow: true, picksAFile: true, ourTabIsInFront: true, followsOurClick: true)
        for owner in [ProbeSheet.Owner.sameProcess, .verifiedSystemService] {
            var sheet = good
            sheet.owner = owner
            XCTAssertTrue(sheet.mayReceiveTheFile)
            for fact in [\ProbeSheet.parentIsOurWindow, \.picksAFile, \.ourTabIsInFront, \.followsOurClick] {
                for value in [false, nil] as [Bool?] {
                    var bad = sheet
                    bad[keyPath: fact] = value
                    XCTAssertFalse(bad.mayReceiveTheFile, "\(owner) \(fact) \(String(describing: value))")
                }
            }
        }
        var named = good
        named.owner = .onlyNamedLikeTheService
        XCTAssertFalse(named.mayReceiveTheFile, "a name proves nothing")
    }

    // MARK: The file, read three minutes later

    private enum Meanwhile: String, CaseIterable { case nothing, originalChanged, copyRemoved, copyReplaced }

    func testTheFileReadThreeMinutesLaterIsTheApprovedOne() async throws {
        for type in [NSBitmapImageRep.FileType.png, .jpeg] {
            for meanwhile in Meanwhile.allCases {
                let approved = try image(type), other = try image(type, shade: 200)
                XCTAssertNotEqual(approved, other)
                let original = try write(approved, "original-\(meanwhile)-\(type.rawValue)")
                let copy = try write(approved, "copy-\(meanwhile)-\(type.rawValue).\(type == .png ? "png" : "jpg")")
                let form = SaveMomentForm()
                defer { form.close() }
                form.file = copy
                try await form.open(.init())
                try await form.pickThumbnail()
                try await form.advance(seconds: 180)
                let early = try await form.reads()
                XCTAssertEqual(early.count, 0, "picking is not reading")
                switch meanwhile {
                case .nothing: break
                case .originalChanged: try other.write(to: original)
                case .copyRemoved: try FileManager.default.removeItem(at: copy)
                case .copyReplaced: try other.write(to: copy)
                }
                let before = try await form.view()
                _ = try await form.saveByHand()
                let after = try await form.view()
                let reads = try await form.reads()
                XCTAssertEqual(reads.map(\.time), [180_000])
                let received = form.requests.first { $0.path == "/api/file" }?.body
                let name = "\(type == .png ? "PNG" : "JPEG") \(meanwhile)"
                switch meanwhile {
                case .nothing, .originalChanged:
                    XCTAssertEqual(received?.probeDigest, approved.probeDigest, name)
                    XCTAssertTrue(after.changes(since: before).contains(.saved), name)
                case .copyRemoved:
                    XCTAssertEqual(reads.map(\.failed), [true], name)
                    XCTAssertEqual(form.requests.count, 0, name)
                    XCTAssertEqual(after.changes(since: before), [.notSaved], name)
                case .copyReplaced:
                    // The engine decides between an error and the new bytes. Neither may pass for the approved file.
                    XCTAssertNotEqual(received?.probeDigest, approved.probeDigest, name)
                }
                let bytes = received.map { $0 == approved ? "zgodne" : "INNE" } ?? "nie wysłano"
                print("SAVE-MOMENT FILE \(name): odczyt po 180 s, bajty \(bytes), \(approved.count) B, błąd odczytu \(reads.contains(where: \.failed))")
            }
        }
    }

    /// Whether the file's own access time shows the read, without a script in the page. Only noted, not required.
    func testNoteWhetherTheAccessTimeShowsTheRead() async throws {
        for preview in [false, true] {
            let copy = try write(image(.png), "access-\(preview).png")
            // macOS moves the access time on the first read after a change, so the last read has to look older than that.
            var times = [timeval(tv_sec: 1_600_000_000, tv_usec: 0), timeval(tv_sec: 1_600_000_100, tv_usec: 0)]
            XCTAssertEqual(utimes(copy.path, &times), 0)
            func wasRead() -> Bool {
                var info = stat()
                return stat(copy.path, &info) == 0 && info.st_atimespec.tv_sec != 1_600_000_000
            }
            XCTAssertFalse(wasRead())
            let form = SaveMomentForm()
            defer { form.close() }
            form.file = copy
            try await form.open(.init(preview: preview))
            try await form.pickThumbnail()
            try await form.advance(seconds: 180)
            let afterPick = wasRead()
            _ = try await form.saveByHand()
            XCTAssertEqual(form.requests.map(\.path), ["/api/file", "/api/save"])
            print("SAVE-MOMENT ACCESS podgląd \(preview): czas dostępu zmieniony po wyborze \(afterPick), po zapisie \(wasRead())")
        }
    }

    // MARK: Helpers

    private func image(_ type: NSBitmapImageRep.FileType, shade: UInt8 = 90) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 36, bitsPerSample: 8,
                                                    samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                                                    bytesPerRow: 64 * 3, bitsPerPixel: 24))
        let pixels = try XCTUnwrap(bitmap.bitmapData)
        for index in 0..<(64 * 36 * 3) { pixels[index] = shade &+ UInt8(index % 51) }
        return try XCTUnwrap(bitmap.representation(using: type, properties: [:]))
    }

    private func write(_ data: Data, _ name: String) throws -> URL {
        let file = folder.appendingPathComponent(name)
        try data.write(to: file)
        return file
    }
}
