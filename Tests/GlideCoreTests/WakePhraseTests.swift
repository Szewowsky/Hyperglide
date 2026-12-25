import XCTest
@testable import GlideCore

final class WakePhraseTests: XCTestCase {
    func testCanonicalPolishAndEnglishWakePhrasesWithCommands() {
        XCTAssertEqual(WakePhrase.match("Hej Hyperglide, otwórz Notatki."), .command("otwórz Notatki."))
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, open Safari"), .command("open Safari"))
        XCTAssertEqual(WakePhrase.match("Hej, Hyper Glide: pokaż półkę"), .command("pokaż półkę"))
        XCTAssertEqual(WakePhrase.match("  HEY   HYPERGLIDE!   scroll down  "), .command("scroll down"))
        XCTAssertEqual(WakePhrase.match("Hej Hyperglide — zapisz to jako Test 123"), .command("zapisz to jako Test 123"))
        XCTAssertEqual(WakePhrase.match("Hej. Hyperglide, pokaż co ma na półce"), .command("pokaż co ma na półce"))
    }

    func testWakePhraseAloneReturnsWakeOnly() {
        for phrase in ["Hej Hyperglide", "Hej, Hyperglide.", "Hey Hyperglide!", "Hey Hyper Glide", "  hej hyperglide?  "] {
            XCTAssertEqual(WakePhrase.match(phrase), .wakeOnly, phrase)
        }
    }

    func testBareProductNameWithoutGreetingIsRejected() {
        let bare = [
            "Hyperglide",
            "Hyperglide, otwórz Notatki",
            "Hyperglide open Safari",
            "Hyper Glide pokaż półkę",
            "Ostatnio używam Hyperglide na streamie",
            "Cześć, hej Hyperglide, otwórz Notatki",
            "Powiedziałem hej Hyperglide wczoraj",
        ]
        for text in bare {
            XCTAssertEqual(WakePhrase.match(text), .none, text)
        }
    }

    func testNarrativeFollowingWordsAreRejected() {
        let narratives = [
            "Hej, Hyperglide ma nową wersję",
            "Hej Hyperglide jest naprawdę szybki",
            "Hej Hyperglide to świetne narzędzie",
            "Hej Hyperglide był wczoraj aktualizowany",
            "Hej Hyperglide była świetna prezentacja",
            "Hej Hyperglide będzie miał nową funkcję",
            "Hej Hyperglide działa lokalnie",
            "Hej Hyperglide obsługuje dwa modele",
            "Hej Hyperglide wspiera język polski",
            "Hej Hyperglide wygląda dobrze",
            "Hey, Hyperglide is awesome",
            "Hey, Hyperglide isn't running",
            "Hey, Hyperglide has a new feature",
            "Hey, Hyperglide was updated today",
            "Hey, Hyperglide works offline",
            "Hey, Hyperglide does local transcription",
            "Hey, Hyperglide runs on Apple Silicon",
            "Hey, Hyperglide's new release is out",
        ]
        for text in narratives {
            XCTAssertEqual(WakePhrase.match(text), .none, text)
        }
    }

    func testShortRefusalsAndPoliteCommandsPassAfterWakePhrase() {
        XCTAssertEqual(WakePhrase.match("Hej Hyperglide, nie"), .command("nie"))
        XCTAssertEqual(WakePhrase.match("Hej Hyperglide, stop"), .command("stop"))
        XCTAssertEqual(WakePhrase.match("Hej Hyperglide, anuluj"), .command("anuluj"))
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, no"), .command("no"))
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, stop"), .command("stop"))
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, cancel"), .command("cancel"))
        XCTAssertEqual(WakePhrase.match("Hej Hyperglide, możesz otworzyć Notatki"), .command("możesz otworzyć Notatki"))
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, can you open Notes"), .command("can you open Notes"))
    }

    func testCalibratedMishearingsMatchWhileWeakGreetingStaysStrict() {
        // Calibrated Polish and English mishearings.
        XCTAssertEqual(WakePhrase.match("Hej Hyperglida, otwórz kalkulator."), .command("otwórz kalkulator."))
        XCTAssertEqual(WakePhrase.match("Hej hyperglidy."), .wakeOnly)
        XCTAssertEqual(WakePhrase.match("Hej hyperglizę, otwórz ustawienia"), .command("otwórz ustawienia"))
        XCTAssertEqual(WakePhrase.match("Hej hypergliwy."), .wakeOnly)
        XCTAssertEqual(WakePhrase.match("Heich hyperglide Stop."), .command("Stop."))
        XCTAssertEqual(WakePhrase.match("Hy hyperglide."), .wakeOnly)
        XCTAssertEqual(WakePhrase.match("Hejterglide, stop."), .command("stop."))
        XCTAssertEqual(WakePhrase.match("Hei Hyperglide, pokaż półkę"), .command("pokaż półkę"))
        XCTAssertEqual(WakePhrase.match("Hey high for glide, close this tab"), .command("close this tab"))
        XCTAssertEqual(WakePhrase.match("Hey hi for glide, no"), .command("no"))
        XCTAssertEqual(WakePhrase.match("Hey hiper glide"), .wakeOnly)
        // B1 (ticket 09 audit): "a" is NOT a greeting — Polish/English sentences starting with "A Hyperglide..." must never wake!
        XCTAssertEqual(WakePhrase.match("A hyperglide, open Notes"), .none)
        XCTAssertEqual(WakePhrase.match("A hyper glide, scroll down"), .none)
        XCTAssertEqual(WakePhrase.match("A Hyperglide pokazuje ten pasek"), .none)
        XCTAssertEqual(WakePhrase.match("A Hyperglide zamyka wtedy wszystkie okna"), .none)
        XCTAssertEqual(WakePhrase.match("A Hyperglide usuwa ten plik"), .none)
        XCTAssertEqual(WakePhrase.match("A Hyperglide shows the bar"), .none)
        XCTAssertEqual(WakePhrase.match("A Hyperglide closes all windows"), .none)
        XCTAssertEqual(WakePhrase.match("A Hyperglide deletes this file"), .none)

        // Narrative and unrelated sentences starting with "A ..." stay rejected too.
        XCTAssertEqual(WakePhrase.match("A Hyperglide is fast"), .none)
        XCTAssertEqual(WakePhrase.match("A hyperlink works"), .none)
        XCTAssertEqual(WakePhrase.match("A super glide mouse"), .none)
        XCTAssertEqual(WakePhrase.match("A high for glide test"), .none)
    }

    func testSimilarNonWakePhrasesAreRejected() {
        let nonWake = [
            "",
            "   ",
            "Hej",
            "Hey",
            "hyperlink",
            "Hej, hyperlink nie działa",
            "Hej, Haniu, otwórz notatki",
            "Hej, hipermarket jest zamknięty",
            "Hey, hyperdrive is ready",
            "Hey guys, open Notes",
        ]
        for text in nonWake {
            XCTAssertEqual(WakePhrase.match(text), .none, text)
        }
    }

    func testNameIsRecognizedBySoundInSpellingsNeverListed() {
        let heard = ["Hej super glida!", "Hey hyperlight, stop", "Hej typer glidę, stop", "Hej, fyper glida, stop",
                     "Hejfy per glida, stop", "Haife per gli dă, stop", "Hey, hey hyperglide, stop", "Hej hejperglaje, stop",
                     "Hej Hyperglidle.", "Hey hyped light, stop", "Hey hype of light, stop"]
        for text in heard {
            XCTAssertNotEqual(WakePhrase.match(text), .none, text)
        }
        XCTAssertEqual(WakePhrase.match("Hej typer glidę, klej drugi wpis."), .command("klej drugi wpis."))
        XCTAssertEqual(WakePhrase.match("Hejfy per glida, nie rupta."), .command("nie rupta."))
        XCTAssertEqual(WakePhrase.match("Hej hejperglay, co jest na ekranie?"), .command("co jest na ekranie?"))
    }

    func testRealWordsThatSoundCloseNeverWakeNorEarnASecondReading() {
        let real = ["Hej, hyperlink nie działa", "Hej, hiperłącze otwórz", "Hey, hyperloop now", "Hey, hyperdrive engines",
                    "Hey, super glue fixes everything", "Hey, super glad to see you", "Hej, super klej trzyma wszystko",
                    "Hey, superb light in this photo", "Hey, super light jacket", "Hey, hyperglycemia is dangerous",
                    "Hej, super gra", "Hey, I forgot my keys", "Hej, super", "Hej, Haniu, stop"]
        for text in real {
            XCTAssertEqual(WakePhrase.match(text), .none, text)
            XCTAssertFalse(WakePhrase.isAlmost(text), text)
        }
        XCTAssertEqual(WakePhrase.match("Hey, hyperlight is a brand"), .none)
        XCTAssertEqual(WakePhrase.match("Hey, hyper video games"), .none)
    }

    func testMoreNarrationIsRejectedButRefusalsAndQuestionsAreNot() {
        for text in ["Hej, Hyperglide nie działa", "Hej, Hyperglide się zawiesił", "Hej, Hyperglide mi się podoba",
                     "Hey, Hyperglide can do that already", "Hey, Hyperglide and Safari are open",
                     "Hey, hyperglide settings window looks clean", "Hej, hyperglidema nowy ekran"] {
            XCTAssertEqual(WakePhrase.match(text), .none, text)
        }
        XCTAssertEqual(WakePhrase.match("Hej Hyperglide, nie, to złe"), .command("nie, to złe"))
        XCTAssertEqual(WakePhrase.match("Hej Hyperglide, nie rób tego"), .command("nie rób tego"))
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, settings"), .command("settings"))
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, can we stop"), .command("can we stop"))
        // W1 (ticket 09 audit): "to" and "and" after appParts ("new", "latest", "settings") are commands, not narration.
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, new message to Anna"), .command("new message to Anna"))
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, new email to John"), .command("new email to John"))
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, new note and call it Groceries"), .command("new note and call it Groceries"))
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, new tab to the right"), .command("new tab to the right"))
        XCTAssertEqual(WakePhrase.match("Hey Hyperglide, settings and privacy"), .command("settings and privacy"))
    }

    func testLastWordOfCutOffAudioDoesNotMakeItNarration() {
        XCTAssertEqual(WakePhrase.match("Hej hyperglide, było..."), .none)
        XCTAssertEqual(WakePhrase.match("Hej hyperglide, było...", isCutOff: true), .command("było..."))
        XCTAssertEqual(WakePhrase.match("Hej, Hyperglide ma nową", isCutOff: true), .none)
    }

    func testAlmostHeardPhraseIsNeitherAMatchNorNarration() {
        XCTAssertEqual(WakePhrase.match("Hey hypogly."), .none)
        XCTAssertTrue(WakePhrase.isAlmost("Hey hypogly."))
        XCTAssertFalse(WakePhrase.isAlmost("Hej Hyperglide, stop"), "a match needs no second reading")
        XCTAssertFalse(WakePhrase.isAlmost("Hyperglide, open settings."))
        XCTAssertTrue(WakePhrase.isAlmost("Hyperglide, open settings.", wasHeard: true))
        XCTAssertTrue(WakePhrase.isAlmost("Hey high for the light, no.", wasHeard: true))
        XCTAssertFalse(WakePhrase.isAlmost("Hyperglide is fast", wasHeard: true))
        XCTAssertFalse(WakePhrase.isAlmost("Hej, Hyperglide ma nową wersję", wasHeard: true))
        XCTAssertFalse(WakePhrase.isAlmost("Hey, hyperlink that", wasHeard: true))
        XCTAssertFalse(WakePhrase.isAlmost("Otwórz notatki", wasHeard: true))
    }

    func testAudioPaddingProtectsShortSlicesAndCapsPrefixBelowTwoSeconds() {
        XCTAssertEqual(StandbyAudioPadding.padIfNeeded([]), [])

        let shortSamples = [Float](repeating: 0.25, count: 3_200) // 0.2 s (< 0.3 s FluidAudio minimum)
        let padded = StandbyAudioPadding.padIfNeeded(shortSamples)
        XCTAssertEqual(padded.count, 8_000) // 0.5 s
        let lead = StandbyAudioPadding.shortLeadingSilenceSamples
        XCTAssertTrue(padded.prefix(lead).allSatisfy { $0 == 0 })
        XCTAssertEqual(Array(padded[lead..<(lead + 3_200)]), shortSamples)
        XCTAssertTrue(padded.dropFirst(lead + 3_200).allSatisfy { $0 == 0 })

        let alreadyLong = [Float](repeating: 0.1, count: 16_000)
        XCTAssertEqual(StandbyAudioPadding.padIfNeeded(alreadyLong).count, 16_000)

        // Prefix preparation must stay strictly below FluidAudio's 2.0 s retry threshold.
        let longPrefix = [Float](repeating: 0.1, count: 40_000) // 2.5 s
        let prepared = StandbyAudioPadding.preparePrefix(longPrefix, maxSeconds: 1.8)
        XCTAssertEqual(prepared.count, 28_800) // 1.8 s < 2.0 s (32,000 samples)
        let clampedEvenIfOverconfigured = StandbyAudioPadding.preparePrefix(longPrefix, maxSeconds: 2.5)
        XCTAssertLessThan(clampedEvenIfOverconfigured.count, 32_000)
    }
}
