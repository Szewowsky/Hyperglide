import Foundation
import XCTest
@testable import GlideCore

final class HandoverLimitFormattingTests: XCTestCase {
    private var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testWhenClauseAndUntilFragmentPolishAndEnglish() {
        let cal = utcCalendar
        // 2026-12-25 is a Friday.
        let now = date(2026, 12, 25, 10, 0)
        let today = date(2026, 12, 25, 14, 0)
        let nextTuesday = date(2026, 12, 29, 14, 0) // +4 days, Tuesday
        let nextWednesday = date(2026, 12, 30, 14, 0) // +5 days, Wednesday
        let eightDays = date(2027, 1, 2, 14, 0) // +8 days

        let pl24 = Locale(identifier: "pl_PL")
        let en12 = Locale(identifier: "en_US")

        XCTAssertEqual(
            HandoverLimitFormatting.whenClause(for: today, now: now, language: .polish, calendar: cal, timeLocale: pl24),
            "o 14:00"
        )
        XCTAssertTrue(
            HandoverLimitFormatting.whenClause(for: today, now: now, language: .english, calendar: cal, timeLocale: en12)
                .hasPrefix("at 2:00")
        )
        // Polish Tuesday uses "we", not "w".
        let plTuesday = HandoverLimitFormatting.whenClause(for: nextTuesday, now: now, language: .polish, calendar: cal, timeLocale: pl24)
        XCTAssertTrue(plTuesday.hasPrefix("we "), "expected 'we' for Tuesday, got: \(plTuesday)")
        XCTAssertTrue(plTuesday.contains("14:00"), plTuesday)

        let plWed = HandoverLimitFormatting.whenClause(for: nextWednesday, now: now, language: .polish, calendar: cal, timeLocale: pl24)
        XCTAssertTrue(plWed.hasPrefix("w "), "expected 'w' for Wednesday, got: \(plWed)")

        let plEight = HandoverLimitFormatting.whenClause(for: eightDays, now: now, language: .polish, calendar: cal, timeLocale: pl24)
        XCTAssertTrue(plEight.contains("14:00") && plEight.contains("2"), plEight)
        XCTAssertFalse(plEight.hasPrefix("w "), "7-8 days out should use date, not weekday: \(plEight)")

        let enEight = HandoverLimitFormatting.whenClause(for: eightDays, now: now, language: .english, calendar: cal, timeLocale: en12)
        XCTAssertTrue(enEight.contains("January 2"), enEight)

        // Until fragment for untrusted date shows time only.
        XCTAssertEqual(
            HandoverLimitFormatting.untilFragment(for: eightDays, now: now, resetDateIsTrusted: false,
                                                  language: .polish, calendar: cal, timeLocale: pl24),
            "14:00"
        )
        XCTAssertTrue(
            HandoverLimitFormatting.untilFragment(for: nextTuesday, now: now, resetDateIsTrusted: true,
                                                  language: .english, calendar: cal, timeLocale: en12)
                .contains("Tue")
        )
        XCTAssertTrue(
            HandoverLimitFormatting.untilFragment(for: eightDays, now: now, resetDateIsTrusted: true,
                                                  language: .english, calendar: cal, timeLocale: en12)
                .contains("Jan 2")
        )
    }

    func testCountdownBucketsAndDelays() {
        XCTAssertEqual(HandoverLimitFormatting.countdownBucket(remainingSeconds: 60), 60)
        XCTAssertEqual(HandoverLimitFormatting.countdownBucket(remainingSeconds: 51), 60)
        XCTAssertEqual(HandoverLimitFormatting.countdownBucket(remainingSeconds: 50), 50)
        XCTAssertEqual(HandoverLimitFormatting.countdownBucket(remainingSeconds: 40), 40)
        XCTAssertEqual(HandoverLimitFormatting.countdownBucket(remainingSeconds: 10), 10)
        XCTAssertEqual(HandoverLimitFormatting.countdownBucket(remainingSeconds: 9.9), 0)
        XCTAssertEqual(HandoverLimitFormatting.countdownBucket(remainingSeconds: 0), 0)
        XCTAssertNil(HandoverLimitFormatting.delayUntilNextBucket(remainingSeconds: 9.5))
        XCTAssertNotNil(HandoverLimitFormatting.delayUntilNextBucket(remainingSeconds: 50))

        XCTAssertTrue(HandoverLimitFormatting.countdownText(remainingSeconds: 50, language: .polish).contains("50 s"))
        XCTAssertEqual(
            HandoverLimitFormatting.countdownText(remainingSeconds: 8, language: .polish),
            L10n.tr("limit.card.countdown_last", language: .polish)
        )
        XCTAssertEqual(
            HandoverLimitFormatting.countdownText(remainingSeconds: 8, language: .english),
            L10n.tr("limit.card.countdown_last", language: .english)
        )
    }

    func testUnknownCriticalHeadlineCoversSubmitAndMultiple() {
        XCTAssertEqual(
            HandoverLimitFormatting.unknownCriticalHeadline(for: [.send], language: .polish),
            "Sprawdź, czy wiadomość wyszła"
        )
        XCTAssertEqual(
            HandoverLimitFormatting.unknownCriticalHeadline(for: [.publish], language: .english),
            "Check if it was published"
        )
        XCTAssertEqual(
            HandoverLimitFormatting.unknownCriticalHeadline(for: [.pay], language: .polish),
            "Sprawdź, czy płatność przeszła"
        )
        XCTAssertEqual(
            HandoverLimitFormatting.unknownCriticalHeadline(for: [.delete], language: .english),
            "Check if it was deleted"
        )
        XCTAssertEqual(
            HandoverLimitFormatting.unknownCriticalHeadline(for: [.submit], language: .polish),
            "Sprawdź, czy ten krok się udał"
        )
        XCTAssertEqual(
            HandoverLimitFormatting.unknownCriticalHeadline(for: [.submit], language: .english),
            "Check if that step worked"
        )
        XCTAssertEqual(
            HandoverLimitFormatting.unknownCriticalHeadline(for: [.send, .delete], language: .polish),
            "Sprawdź, czy ten krok się udał"
        )
    }

    func testSubstitutionTextDistinguishesCurrentTaskAndUntilReset() {
        let now = date(2026, 12, 25, 10, 0)
        let resetsAt = date(2026, 12, 25, 14, 0)
        let codex = HandoverSuccessor(providerID: "codex", modelID: "codex/gpt-6.3-astra",
                                      providerName: "Codex", modelDisplayName: "gpt-6.3-astra")
        let thisTask = HandoverSubstitution(limitedProvider: .claude, resetsAt: resetsAt,
                                            resetDateIsTrusted: true, successor: codex, scope: .currentTaskOnly)
        let untilReset = HandoverSubstitution(limitedProvider: .claude, resetsAt: resetsAt,
                                              resetDateIsTrusted: true, successor: codex, scope: .untilReset)
        let pl24 = Locale(identifier: "pl_PL")

        XCTAssertEqual(
            HandoverLimitFormatting.substitutionText(thisTask, now: now, language: .polish,
                                                     calendar: utcCalendar, timeLocale: pl24),
            "Codex kończy to zadanie za Claude"
        )
        XCTAssertEqual(
            HandoverLimitFormatting.substitutionText(untilReset, now: now, language: .polish,
                                                     calendar: utcCalendar, timeLocale: pl24),
            "Codex zastępuje Claude do 14:00"
        )
    }

    func testLimitLocalizationParityAndForbiddenPhrases() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plURL = repoRoot.appendingPathComponent("Sources/GlideCore/Resources/pl.lproj/Localizable.strings")
        let enURL = repoRoot.appendingPathComponent("Sources/GlideCore/Resources/en.lproj/Localizable.strings")
        let plDict = try XCTUnwrap(NSDictionary(contentsOf: plURL) as? [String: String])
        let enDict = try XCTUnwrap(NSDictionary(contentsOf: enURL) as? [String: String])

        let plKeys = Set(plDict.keys.filter { $0.hasPrefix("limit.") || $0.hasPrefix("settings.limit.") })
        let enKeys = Set(enDict.keys.filter { $0.hasPrefix("limit.") || $0.hasPrefix("settings.limit.") })
        XCTAssertEqual(plKeys, enKeys)
        XCTAssertGreaterThan(plKeys.count, 55)

        let forbidden = ["inna firma", "zostaje na tym Macu", "zostają na tym Macu", "—", "%1$@", "%2$@"]
        for key in plKeys.sorted() {
            let pl = try XCTUnwrap(plDict[key])
            let en = try XCTUnwrap(enDict[key])
            let plArgs = pl.components(separatedBy: "%@").count - 1
            let enArgs = en.components(separatedBy: "%@").count - 1
            XCTAssertEqual(plArgs, enArgs, "placeholder count mismatch for \(key)")
            for phrase in forbidden {
                XCTAssertFalse(pl.localizedCaseInsensitiveContains(phrase), "PL \(key) contains forbidden '\(phrase)'")
                XCTAssertFalse(en.localizedCaseInsensitiveContains(phrase), "EN \(key) contains forbidden '\(phrase)'")
            }
        }
        // Coordinator decision: unambiguous Polish labels.
        XCTAssertEqual(plDict["settings.limit.claude"], "Zamiast Claude")
        XCTAssertEqual(plDict["settings.limit.codex"], "Zamiast Codex")
        XCTAssertEqual(enDict["settings.limit.claude"], "Takes over from Claude")
        XCTAssertEqual(enDict["settings.limit.codex"], "Takes over from Codex")

        // Unused reason keys were removed after switching .bothFailed to structured limit.reason.* formatting.
        for removed in ["limit.reason.no_reply", "limit.reason.account_unknown",
                        "limit.reason.changed", "limit.reason.clip_busy"] {
            XCTAssertNil(plDict[removed], "PL should not contain unused key \(removed)")
            XCTAssertNil(enDict[removed], "EN should not contain unused key \(removed)")
        }
    }

    func testExhaustedReasonFormattingPolishAndEnglish() {
        let now = date(2026, 12, 25, 10, 0)
        let today14 = date(2026, 12, 25, 14, 0)
        let pl24 = Locale(identifier: "pl_PL")
        let en12 = Locale(identifier: "en_US")

        let plWithDate = HandoverLimitFormatting.exhaustedReason(
            for: .claude, resetsAt: today14, resetDateIsTrusted: true,
            now: now, language: .polish, calendar: utcCalendar, timeLocale: pl24
        )
        XCTAssertTrue(plWithDate.contains("Claude") && plWithDate.contains("14:00"), plWithDate)

        let plNoDate = HandoverLimitFormatting.exhaustedReason(
            for: .codex, resetsAt: today14, resetDateIsTrusted: false,
            now: now, language: .polish, calendar: utcCalendar, timeLocale: pl24
        )
        XCTAssertTrue(plNoDate.contains("Codex") && !plNoDate.contains("14:00"), plNoDate)

        let enWithDate = HandoverLimitFormatting.exhaustedReason(
            for: .claude, resetsAt: today14, resetDateIsTrusted: true,
            now: now, language: .english, calendar: utcCalendar, timeLocale: en12
        )
        XCTAssertTrue(enWithDate.contains("Claude") && enWithDate.contains("2:00"), enWithDate)
    }

    func testHandoverVoiceGateTiesWordsToTheCardTheyWereSaidOn() {
        var gate = HandoverVoiceGate()
        let cardA = UUID(), cardB = UUID()
        let beforeAnyCard = gate.stamp
        XCTAssertEqual(gate.decision(for: beforeAnyCard), .normal)

        gate.cardChanged(to: cardA)
        let onCardA = gate.stamp
        XCTAssertEqual(gate.decision(for: beforeAnyCard), .forwardToCard, "the card opened while the words were said")
        XCTAssertEqual(gate.decision(for: onCardA), .forwardToCard)

        // Closed: neither the words said on it nor those begun before it may go anywhere.
        gate.cardChanged(to: nil)
        XCTAssertEqual(gate.decision(for: beforeAnyCard), .discard)
        XCTAssertEqual(gate.decision(for: onCardA), .discard)
        // What is said after it is ordinary speech again, also in the same conversation.
        let afterCardA = gate.stamp
        XCTAssertEqual(gate.decision(for: afterCardA), .normal)

        // Another card: a "no" to the first one says nothing about it.
        gate.cardChanged(to: cardB)
        XCTAssertEqual(gate.decision(for: onCardA), .discard)
        XCTAssertEqual(gate.decision(for: afterCardA), .forwardToCard)
        // The same card reported twice is one change.
        let onCardB = gate.stamp
        gate.cardChanged(to: cardB)
        XCTAssertEqual(gate.stamp, onCardB)
    }
}
