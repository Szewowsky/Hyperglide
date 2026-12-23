import XCTest
import GlideCore
@testable import Glide

final class ParakeetLanguageTests: XCTestCase {
    /// A language Settings offers for Parakeet but the library doesn't know would be guessed again, in any alphabet.
    func testEveryOfferedLatinLanguageReachesTheModel() {
        let others: Set<String> = ["bg", "el", "ru", "uk"] // Their app names are in Latin letters.
        for code in others { XCTAssertNil(VoiceModelStore.parakeetLanguage(code), code) }
        for code in VoiceModelLanguages.parakeet.subtracting(others) {
            XCTAssertEqual(VoiceModelStore.parakeetLanguage(code)?.rawValue, code)
        }
    }

    func testPolishAndEnglishKeepTheLatinAlphabet() {
        XCTAssertEqual(VoiceModelStore.parakeetLanguage("pl")?.script, .latin)
        XCTAssertEqual(VoiceModelStore.parakeetLanguage("en")?.script, .latin)
    }
}
