import Foundation

/// Other spellings of a Polish word that sound the same, made by rule and apart from the rules of the app
/// (`HeardSpelling`): letters are swapped here, sounds are compared there.
public enum SameSoundSpellings {
    private static let voiced = ["b": "p", "d": "t", "g": "k", "w": "f", "z": "s", "ź": "ś", "ż": "sz", "rz": "sz", "dź": "ć"]
    private static let voiceless: Set<String> = ["p", "t", "k", "f", "s", "ś", "sz", "c", "ć", "cz", "ch"]
    private static let digraphs: Set<String> = ["ch", "rz", "sz", "cz", "dz", "dź", "dż"]

    private static func units(_ word: String) -> [String] {
        var units: [String] = []
        for letter in word {
            if let last = units.last, digraphs.contains(last + String(letter)) {
                units[units.count - 1] += String(letter)
            } else {
                units.append(String(letter))
            }
        }
        return units
    }

    /// Every single change, then all of the first choices at once.
    public static func of(_ word: String) -> [String] {
        let units = units(word.lowercased())
        var changes: [Int: [String]] = [:]
        for (index, unit) in units.enumerated() {
            let next = index + 1 < units.count ? units[index + 1] : nil
            let isQuiet = next.map(voiceless.contains) ?? true
            let followsVoiceless = index > 0 && voiceless.contains(units[index - 1])
            var other: [String] = []
            switch unit {
            case "ó": other = ["u"]
            case "u": other = ["ó"]
            case "ż": other = ["rz"]
            case "rz": other = ["ż"]
            case "ch": other = ["h"]
            case "h": other = ["ch"]
            case "ą", "ę":
                let vowel = unit == "ą" ? "o" : "e"
                if let next, ["t", "d", "k", "g", "c", "cz", "dz", "ć", "dź"].contains(next) { other = [vowel + "n"] }
                if let next, ["p", "b"].contains(next) { other = [vowel + "m"] }
                if next == nil, unit == "ę" { other = ["e"] }
            default: break
            }
            if isQuiet || (followsVoiceless && ["w", "rz"].contains(unit)), let quiet = voiced[unit] { other.insert(quiet, at: 0) }
            if isQuiet { other += voiced.filter { $0.value == unit }.keys.sorted() }
            if !other.isEmpty { changes[index] = other }
        }
        var spellings: [String] = []
        for (index, others) in changes.sorted(by: { $0.key < $1.key }) {
            for other in others {
                var changed = units
                changed[index] = other
                spellings.append(changed.joined())
            }
        }
        if changes.count > 1 {
            spellings.append(units.indices.map { changes[$0]?.first ?? units[$0] }.joined())
        }
        return spellings
    }

    /// `phrase` with one word at a time in each of its other spellings, then with every word changed.
    public static func ofPhrase(_ phrase: String) -> [String] {
        var parts: [(text: String, isWord: Bool)] = []
        for character in phrase {
            let isWord = character.isLetter || character.isNumber
            if let last = parts.last, last.isWord == isWord {
                parts[parts.count - 1].text.append(character)
            } else {
                parts.append((String(character), isWord))
            }
        }
        let spellings = parts.map { $0.isWord ? of($0.text) : [] }
        var phrases: [String] = []
        for index in parts.indices {
            for spelling in spellings[index] {
                phrases.append(parts.indices.map { $0 == index ? spelling : parts[$0].text }.joined())
            }
        }
        if !phrases.isEmpty { phrases.append(parts.indices.map { spellings[$0].last ?? parts[$0].text }.joined()) }
        return phrases
    }
}
