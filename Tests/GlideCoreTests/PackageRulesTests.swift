import Security
import XCTest
@testable import GlideCore

final class PackageRulesTests: XCTestCase {
    private func version(_ build: Int) throws -> UpdateVersion {
        try XCTUnwrap(UpdateVersion(shortVersion: "0.6.0", build: build))
    }

    private func expectation(announced: Int = 31, installed: Int = 30, system: [Int] = [15, 2, 0]) throws -> PackageExpectation {
        PackageExpectation(signer: try XCTUnwrap(.developerID(bundleID: "app.hyperglide.mac", teamID: "ABCDE12345")),
                           announced: try version(announced), installed: try version(installed), system: system)
    }

    private func facts(build: Int = 31) throws -> PackageFacts {
        PackageFacts(teamID: "ABCDE12345", bundleID: "app.hyperglide.mac", version: try version(build),
                     minimumSystemVersion: "14.0", runsOnAppleSilicon: true)
    }

    private func assertRejected(_ facts: PackageFacts, by expectation: PackageExpectation, _ rejection: PackageRejection,
                                line: UInt = #line) {
        XCTAssertThrowsError(try expectation.check(facts), line: line) {
            XCTAssertEqual($0 as? PackageRejection, rejection, line: line)
        }
    }

    func testAcceptsTheAnnouncedNewerVersionOfTheSamePublisher() throws {
        XCTAssertNoThrow(try expectation().check(facts()))
    }

    func testRefusesAnotherPublisherOrApp() throws {
        var other = try facts()
        other.teamID = "ZZZZZ99999"
        assertRejected(other, by: try expectation(), .team("ZZZZZ99999"))
        other.teamID = nil
        assertRejected(other, by: try expectation(), .team(nil))
        other = try facts()
        other.bundleID = "app.hyperglide.other"
        assertRejected(other, by: try expectation(), .bundleID("app.hyperglide.other"))
        other.bundleID = nil
        assertRejected(other, by: try expectation(), .bundleID(nil))
    }

    func testRefusesAnyVersionButTheAnnouncedAndNewerOne() throws {
        assertRejected(try facts(build: 29), by: try expectation(), .version(try version(29)))
        assertRejected(try facts(build: 32), by: try expectation(), .version(try version(32)))
        // The manifest isn't signed: it could announce an old package as what it is.
        assertRejected(try facts(build: 29), by: try expectation(announced: 29), .notNewer(try version(29)))
        assertRejected(try facts(build: 30), by: try expectation(announced: 30), .notNewer(try version(30)))
        var unreadable = try facts()
        unreadable.version = nil
        assertRejected(unreadable, by: try expectation(), .version(nil))
    }

    func testRefusesAnAppThisMacCannotRun() throws {
        var facts = try facts()
        facts.runsOnAppleSilicon = false
        assertRejected(facts, by: try expectation(), .architecture)
        facts.runsOnAppleSilicon = true
        XCTAssertNoThrow(try expectation(system: [14, 0, 0]).check(facts))
        assertRejected(facts, by: try expectation(system: [13, 6, 9]), .system("14.0"))
        facts.minimumSystemVersion = nil
        assertRejected(facts, by: try expectation(), .system(nil))
    }

    func testTheDeveloperIDRuleNamesTheTeamTheAppAndTheCertificateKind() throws {
        let signer = try XCTUnwrap(PackageSigner.developerID(bundleID: "app.hyperglide.mac", teamID: "ABCDE12345"))
        XCTAssertTrue(signer.mustBeNotarized)
        for part in ["anchor apple generic", #"identifier "app.hyperglide.mac""#, #"certificate leaf[subject.OU] = "ABCDE12345""#,
                     "certificate 1[field.1.2.840.113635.100.6.2.6] exists",
                     "certificate leaf[field.1.2.840.113635.100.6.1.13] exists"] {
            XCTAssertTrue(signer.requirement.contains(part), part)
        }
        XCTAssertFalse(signer.requirement.contains(" or "))
        var requirement: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(signer.requirement as CFString, [], &requirement), errSecSuccess)
    }

    func testIdsThatCouldRewriteTheRuleGiveNoRule() {
        for id in ["", "a\" or anchor apple", "a b", "a\\", "ą", "a\n"] {
            XCTAssertNil(PackageSigner.developerID(bundleID: id, teamID: "ABCDE12345"), id)
            XCTAssertNil(PackageSigner.developerID(bundleID: "app.hyperglide.mac", teamID: id), id)
        }
    }
}
