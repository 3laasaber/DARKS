import Foundation

/// The Pi's own diagnoses, in the app's language.
///
/// The doctor on the Pi writes plain English sentences, some with a number in
/// them. Each sentence is its own key - its words with the numbers taken out -
/// so a sentence this version has no translation for still appears, in
/// English, rather than vanishing.
enum ServerText {
    static func localized(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let (key, numbers) = signature(of: text)
        guard var result = L.optional("srv.\(key)") else { return text }
        for (index, number) in numbers.enumerated() {
            result = result.replacingOccurrences(of: "{\(index + 1)}", with: number)
        }
        return result
    }

    /// "Load 0.93" -> ("load", ["0.93"])
    static func signature(of text: String) -> (key: String, numbers: [String]) {
        var key = "", number = "", numbers: [String] = []
        func finishNumber() {
            while let last = number.last, last == "." || last == "-" { number.removeLast() }
            if !number.isEmpty { numbers.append(number) }
            number = ""
        }
        func separate() { if !key.isEmpty, key.last != "_" { key.append("_") } }

        var previous: [Character] = [" ", " "]
        for character in text.lowercased() {
            defer { previous = [previous[1], character] }
            if number.isEmpty, character.isASCII, character.isNumber,
               previous[1] == "-", !(previous[0].isLetter || previous[0].isNumber) {
                number = "-"
            }
            if character.isASCII, character.isNumber || (character == "." && !number.isEmpty) {
                number.append(character)
                separate()
            } else {
                finishNumber()
                if character.isASCII, character.isLetter { key.append(character) } else { separate() }
            }
        }
        finishNumber()
        while key.last == "_" { key.removeLast() }
        return (String(key.prefix(60)), numbers)
    }
}
