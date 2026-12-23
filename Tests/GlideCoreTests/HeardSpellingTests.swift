import GlideTestSupport
import XCTest
@testable import GlideCore

final class HeardSpellingTests: XCTestCase {
    private let safari = "com.apple.Safari"

    private func actions(_ text: String, tolerant: Bool = true) -> [Action]? {
        let now = Date()
        return InstantCommands.actions(for: text, frontmostBundleID: safari, lastScroll: (at: now, dy: 4), now: now, tolerant: tolerant)
    }

    func testEveryCommandWordIsFoundByItsSound() {
        for word in HeardSpelling.words {
            for spelling in SameSoundSpellings.of(word) {
                let found = HeardSpelling.corrected(spelling) ?? spelling
                XCTAssertEqual(HeardSpelling.folded(found), HeardSpelling.folded(word), "\(word): \(spelling)")
            }
        }
    }

    /// Two command words never share a sound, so no correction can turn one into the other.
    func testNoTwoCommandWordsSoundTheSame() {
        for key in [HeardSpelling.sound, { HeardSpelling.folded(HeardSpelling.sound($0)) }] {
            for (sound, words) in Dictionary(grouping: Set(HeardSpelling.words), by: key) {
                XCTAssertEqual(Set(words.map(HeardSpelling.folded)).count, 1, "\(sound): \(words)")
            }
        }
    }

    func testOtherWordsStay() {
        for text in ["pukasz", "pokażę", "pokaże", "pokazałem", "bułkę", "pokaż półkę", "T3", "Safari", "", "otworzę", "kopiuję", "Rzym"] {
            XCTAssertNil(HeardSpelling.corrected(text), text)
        }
        XCTAssertEqual(HeardSpelling.corrected("Pokasz,  pułkę!"), "pokaż,  półkę!")
    }

    /// The instant shortcuts and scrolls, every one of the tables.
    func testInstantCommandsWrittenAsTheySound() {
        let proper = Dictionary(HeardSpelling.words.map { (HeardSpelling.folded($0), $0) }, uniquingKeysWith: { first, _ in first })
        let tables = [Array(InstantCommands.globalShortcuts.keys), Array(InstantCommands.tabShortcuts.keys),
                      Array(InstantCommands.browserShortcuts.keys), Array(InstantCommands.scrollCommands.keys),
                      ["jeszcze", "jeszcze raz", "wiecej", "troche wiecej", "odrobine wiecej"]]
        var count = 0
        for phrase in tables.flatMap({ $0 }).sorted() {
            let words = phrase.split(separator: " ").map(String.init)
            // The English ones have words of their own.
            guard words.allSatisfy({ proper[$0] != nil }) else {
                XCTAssertTrue(words.contains { Self.english.contains($0) }, "no such word in HeardSpelling: \(phrase)")
                continue
            }
            let expected = actions(phrase, tolerant: false)
            XCTAssertNotNil(expected, phrase)
            for spelling in SameSoundSpellings.ofPhrase(words.map { proper[$0]! }.joined(separator: " ")) {
                count += 1
                XCTAssertEqual(actions(spelling), expected, "\(phrase): \(spelling)")
            }
        }
        XCTAssertGreaterThan(count, 500)
    }

    private static let english: Set<String> = [
        "new", "undo", "redo", "copy", "paste", "select", "save", "find", "zoom", "tab", "reload", "refresh", "back", "forward",
        "scroll", "page",
    ]

    func testTheNameOfTheAppStaysAsSaid() {
        for (text, target) in [("Otfusz Safari", "Safari"), ("otwurz Rzut.", "Rzut"), ("włoncz Kot Pułka", "Kot Pułka"),
                               ("Pszejć do github.com", "github.com"), ("Pszełącz na Slack, proszę", "Slack")] {
            XCTAssertNil(actions(text, tolerant: false), text)
            XCTAssertEqual(actions(text), [.open(target)], text)
        }
        XCTAssertEqual(actions("Otwórz Pułka"), [.open("Pułka")])
    }

    func testAnAddressOpensOnlyAsWritten() {
        XCTAssertEqual(actions("Otfusz https://github.com/AbC"), [.open("https://github.com/AbC")])
        for address in ["https://straße.de/AbC", "straße.de", "straße.digital"] {
            for verb in ["Otwórz", "Otfusz", "open"] { XCTAssertNil(actions("\(verb) \(address)"), "\(verb) \(address)") }
        }
        XCTAssertEqual(actions("Otfusz Hyperglide.digital"), [.open("Hyperglide.digital")])
    }

    func testRefusedAsBefore() {
        for text in ["nie skopiój", "skopiój?", "„skopiój”", "otfusz nie Safari", "otfusz raport.pdf", "otfusz moje okno",
                     "otfusz Safari i znajdź koty", "otfusz pliki", "otfusz", "otfusz Safari?", "kopiuję", "cofnę",
                     "pszewiń stąd aż na sam dół strony"] {
            XCTAssertNil(actions(text), text)
        }
        // A tab shortcut depends on the app in front, however it is written.
        XCTAssertNil(InstantCommands.actions(for: "zamknij kartem", frontmostBundleID: "com.apple.mail", tolerant: true))
        XCTAssertNil(InstantCommands.actions(for: "otfusz nową kartę", frontmostBundleID: "com.apple.mail", tolerant: true))
        XCTAssertNil(InstantCommands.actions(for: "fklej", frontIsSelf: true, tolerant: true))
        XCTAssertNil(InstantCommands.actions(for: "fklej"), "only when asked to be tolerant")
    }
}
