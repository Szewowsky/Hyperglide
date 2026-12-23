import Foundation
import GlideTestSupport
import XCTest

final class InMemoryDefaultsTests: XCTestCase {
    private let prefix = "InMemoryDefaultsTests.\(UUID().uuidString)."

    /// One value of every kind, and the strings the typed reads treat specially.
    private let values: [String: Any] = [
        "true": true, "false": false, "int": 7, "negative": -3, "double": 2.75, "huge": 1e20,
        "YES": "YES", "yes": "yes", "word": "true", "t": "t", "no": "no", "one": "1", "zero": "0", "twelve": "12",
        "fraction": "3.9", "spaced": " 42", "suffixed": "7x", "text": "zażółć", "path": "/tmp/a b", "home": "~/x",
        "date": Date(timeIntervalSince1970: 1.5), "data": Data([1, 2]),
        "strings": ["a", "b"], "mixed": ["a", 1] as [Any], "numbers": [1, 2], "none": [String](),
        "dictionary": ["a": 1, "b": ["c": true]] as [String: Any],
    ]

    /// Every typed read of `key`, as text. The real class throws on an address read from a number or a date.
    private func reads(_ defaults: UserDefaults, _ key: String) -> [String] {
        let value = defaults.object(forKey: key)
        return [
            "object \(value.map { "\(CFGetTypeID($0 as CFTypeRef)) \($0 as! NSObject)" } ?? "nil")",
            "as Bool \(String(describing: value as? Bool))", "as Int \(String(describing: value as? Int))",
            "string \(String(describing: defaults.string(forKey: key)))", "bool \(defaults.bool(forKey: key))",
            "integer \(defaults.integer(forKey: key))", "double \(defaults.double(forKey: key))",
            "float \(defaults.float(forKey: key))", "data \(String(describing: defaults.data(forKey: key)))",
            "array \(String(describing: defaults.array(forKey: key)))",
            "strings \(String(describing: defaults.stringArray(forKey: key)))",
            "dictionary \(String(describing: defaults.dictionary(forKey: key) as NSDictionary?))",
            "url \(value is NSNumber || value is Date ? "-" : String(describing: defaults.url(forKey: key)))",
        ]
    }

    /// The real class holds the same values in its registration domain, which never leaves the process.
    func testValuesReadBackAsFromTheRealClass() throws {
        let real = UserDefaults()
        var values = values
        values["address"] = try NSKeyedArchiver.archivedData(withRootObject: XCTUnwrap(NSURL(string: "https://a.b/c?d=e")),
                                                             requiringSecureCoding: true)
        real.register(defaults: values.reduce(into: [:]) { $0[prefix + $1.key] = $1.value })
        let memory = InMemoryDefaults()
        for (key, value) in values {
            memory.set(value, forKey: prefix + key)
            XCTAssertEqual(reads(memory, prefix + key), reads(real, prefix + key), key)
        }
        XCTAssertEqual(reads(memory, prefix + "missing"), reads(real, prefix + "missing"))
    }

    func testEverySetterSavesItsType() throws {
        let defaults = InMemoryDefaults()
        defaults.set(true, forKey: "bool")
        defaults.set(5, forKey: "int")
        defaults.set(Float(0.5), forKey: "float")
        defaults.set(1.25, forKey: "double")
        XCTAssertEqual(defaults.object(forKey: "bool") as? Bool, true)
        XCTAssertNil(defaults.object(forKey: "int") as? Bool)
        XCTAssertEqual(defaults.integer(forKey: "int"), 5)
        XCTAssertEqual(defaults.float(forKey: "float"), 0.5)
        XCTAssertEqual(defaults.double(forKey: "double"), 1.25)

        let file = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("a b"), page = try XCTUnwrap(URL(string: "https://a.b/c?d=e"))
        defaults.set(file, forKey: "file")
        defaults.set(page, forKey: "page")
        XCTAssertEqual(defaults.string(forKey: "file"), "~/a b")
        XCTAssertEqual(defaults.url(forKey: "file"), file)
        XCTAssertEqual(defaults.url(forKey: "page"), page)

        defaults.set(nil as URL?, forKey: "page")
        defaults.set(nil as Any?, forKey: "int")
        defaults.removeObject(forKey: "bool")
        XCTAssertEqual(Set(defaults.dictionaryRepresentation().keys).intersection(["page", "int", "bool", "file"]), ["file"])
    }

    func testSavedValuesAreCopies() {
        let defaults = InMemoryDefaults(), list = NSMutableArray(array: ["a"])
        defaults.set(list, forKey: "list")
        list.add("b")
        XCTAssertEqual(defaults.stringArray(forKey: "list"), ["a"])
    }

    func testObjectsWithOneNameShareADomainAndOthersReachItByName() throws {
        let name = prefix + "shared", other = InMemoryDefaults()
        let first = try XCTUnwrap(InMemoryDefaults(suiteName: name)), second = try XCTUnwrap(InMemoryDefaults(suiteName: name))
        XCTAssertNil(first.persistentDomain(forName: name), "nothing saved yet")
        first.set("a", forKey: "key")
        XCTAssertEqual(second.string(forKey: "key"), "a")
        XCTAssertNil(other.object(forKey: "key"))
        XCTAssertEqual(other.persistentDomain(forName: name) as? [String: String], ["key": "a"])

        other.setPersistentDomain(["new": 1], forName: name)
        XCTAssertNil(first.object(forKey: "key"))
        XCTAssertEqual(first.integer(forKey: "new"), 1)
        other.removePersistentDomain(forName: name)
        XCTAssertNil(second.object(forKey: "new"))
        XCTAssertNil(second.persistentDomain(forName: name))
    }

    func testRegisteredValuesShowThroughUntilOneIsSaved() throws {
        let name = prefix + "registered", key = prefix + "key"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: name))
        defaults.register(defaults: [key: "registered"])
        XCTAssertEqual(defaults.string(forKey: key), "registered")
        XCTAssertNil(defaults.persistentDomain(forName: name))
        defaults.set("saved", forKey: key)
        XCTAssertEqual(defaults.dictionaryRepresentation()[key] as? String, "saved")
        defaults.removeObject(forKey: key)
        XCTAssertEqual(defaults.string(forKey: key), "registered")
    }

    /// A real object with the same name asks the preferences service: it must know nothing. Reading creates no file.
    func testNothingReachesTheRealPreferences() throws {
        let name = prefix + "real"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: name))
        defaults.set("a", forKey: prefix + "key")
        XCTAssertTrue(defaults.synchronize())
        let real = UserDefaults()
        XCTAssertNil(real.object(forKey: prefix + "key"))
        XCTAssertNil(real.persistentDomain(forName: name))
        XCTAssertNil(CFPreferencesCopyAppValue((prefix + "key") as CFString, name as CFString))
    }

    /// Only this file and the store itself may name the real class; every other test takes `InMemoryDefaults`. This finds
    /// the forms below, not a default argument left out of a call with other arguments.
    func testNoOtherTestUsesRealPreferences() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let forbidden = try [
            #"\bUserDefaults\s*(\.\s*init\s*)?\("#, // a real domain, or the test runner's own
            #"\bUserDefaults\s*\.\s*standard\b"#,
            #"[dD]efaults:\s*\.(standard|init)\b"#,
            #"\bCFPreferencesSet"#,
            #"\b(AppSettings|GlideStudioMode|RecentModelPairs)\s*\(\s*\)"#, // .standard by default
            #"\bAppSettings\s*\(\s*preferredLanguages:"#,
            #"\b(AppSettings|ReasoningEffortStore)\s*\.\s*(shared|standard)\b"#,
        ].map { try NSRegularExpression(pattern: $0) }
        let files = try XCTUnwrap(FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && !["InMemoryDefaults.swift", "InMemoryDefaultsTests.swift"].contains($0.lastPathComponent) }
        XCTAssertGreaterThan(files.count, 100, "the tests are where this looks for them")
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for expression in forbidden {
                for match in expression.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                    let range = try XCTUnwrap(Range(match.range, in: source))
                    let line = source[..<range.lowerBound].filter { $0 == "\n" }.count + 1
                    XCTFail("\(file.lastPathComponent):\(line): \(source[range]) reaches the Mac's preferences; use InMemoryDefaults")
                }
            }
        }
    }
}
