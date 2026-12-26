import Foundation

// MARK: - Rendering helpers

extension SpokenForms {
    static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x30 && scalar.value <= 0x39
    }

    static func isASCIIDigit(_ character: Character) -> Bool {
        character == "0" || character == "1" || character == "2" || character == "3"
            || character == "4" || character == "5" || character == "6" || character == "7"
            || character == "8" || character == "9"
    }

    /// Splits on both separators in one pass, dropping empties, so "src//auth/" and
    /// "src\auth" reduce to the same two segments. Windows hands back backslashes and
    /// Electron sidebars hand back forward slashes for the same file.
    static func allSegments(of name: String) -> [String] {
        name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
    }

    static func stem(of basename: String, extension ext: String?) -> String {
        guard let ext else { return basename }
        return String(basename.dropLast(ext.count + 1))
    }

    /// All uppercase, two to five letters: the shape that carries two pronunciations.
    ///
    /// A single capital is not an acronym — "AView" is "a view", not "ay view". The upper
    /// bound is what keeps "README.md" from generating "r e a d m e" as its *first* variant
    /// and pushing "readme" down the list: past five letters an all-caps token is a word
    /// somebody shouted, not initials somebody will spell.
    static func isAcronymRun(_ token: String) -> Bool {
        token.count >= 2 && token.count <= 5 && token.allSatisfy { $0.isLetter && $0.isUppercase }
    }

    /// Casing worth preserving in a bias phrase: any all-caps run, spelled out or not, since
    /// "HTTP server" is how the engine should write it back even though nobody spells
    /// "CHANGELOG".
    static func isAllUppercase(_ token: String) -> Bool {
        token.count >= 2 && token.allSatisfy { $0.isLetter && $0.isUppercase }
    }

    /// Filler is dropped before the walk, with one exception, and the exception is the whole
    /// reason this is a function: "a" is both the article and the first letter of API, and a
    /// spelled-out acronym reaches us as three separate tokens. Dropping it cost
    /// "a p i client swift" its match against APIClient.swift entirely — coverage halved and
    /// the score fell to 0.63, below the confidence line, for the one phrasing the acronym
    /// handling exists to serve. A single character left in the list costs one leftover slot,
    /// and the slack in step 5 absorbs it.
    static func isFiller(_ token: String) -> Bool {
        spokenFiller.contains(token) && token.count > 1
    }

    /// How one identifier token can be said, most likely first.
    ///
    /// The same list is used by `variants` to generate and by `score` to align, which is the
    /// only reason the two agree about "a p i" being one token's worth of speech.
    static func renderings(ofNameToken token: String) -> [String] {
        if isAcronymRun(token) {
            let spaced = token.lowercased().map(String.init).joined(separator: " ")
            let word = token.lowercased()
            return [spaced, word]
        }
        if token.allSatisfy(isASCIIDigit) {
            var out: [String] = []
            out.append(token.map { Self.digitWords[$0] ?? String($0) }.joined(separator: " "))
            if token.contains("0") {
                out.append(token.map { $0 == "0" ? "zero" : (Self.digitWords[$0] ?? String($0)) }
                    .joined(separator: " "))
            }
            // A leading zero means the run is an identifier, not a quantity: "007" is
            // "oh oh seven" and never "seven", so the whole-number form is suppressed.
            if !(token.count > 1 && token.first == "0"),
               let value = Int(token), let words = numberWords(value) {
                out.append(words)
            }
            out.append(token)
            return Self.deduplicated(out)
        }
        return [token.lowercased()]
    }

    /// "0" is "oh" rather than "zero" by default because that is what people say inside a
    /// name — "four oh four", "v zero point two" is the odd one out.
    static let digitWords: [Character: String] = [
        "0": "oh", "1": "one", "2": "two", "3": "three", "4": "four",
        "5": "five", "6": "six", "7": "seven", "8": "eight", "9": "nine",
    ]

    static let smallNumberWords = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
        "seventeen", "eighteen", "nineteen",
    ]

    static let tensWords = [
        "", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
    ]

    /// English for 0…9999, or nil past that. Version and status numbers live inside that
    /// range; a hash or a timestamp is not something anyone reads out as a quantity, and
    /// generating "one billion two hundred..." for one would only add noise to the cap.
    static func numberWords(_ value: Int) -> String? {
        guard value >= 0, value <= 9999 else { return nil }
        if value < 20 { return smallNumberWords[value] }
        if value < 100 {
            let tens = tensWords[value / 10]
            let ones = value % 10
            return ones == 0 ? tens : "\(tens) \(smallNumberWords[ones])"
        }
        if value < 1000 {
            let hundreds = "\(smallNumberWords[value / 100]) hundred"
            let rest = value % 100
            return rest == 0 ? hundreds : "\(hundreds) \(numberWords(rest) ?? "")"
        }
        let thousands = "\(smallNumberWords[value / 1000]) thousand"
        let rest = value % 1000
        return rest == 0 ? thousands : "\(thousands) \(numberWords(rest) ?? "")"
    }

    /// The cartesian product of each token's renderings, all-first combination first.
    ///
    /// Capped at eight phrases. Two acronym runs and a digit run in one name is enough to
    /// generate twelve, and the ninth phrase is always a pronunciation nobody used spliced
    /// onto another one nobody used.
    static func phrases(for tokens: [String]) -> [String] {
        var out: [String] = [""]
        for token in tokens {
            let options = renderings(ofNameToken: token)
            var next: [String] = []
            for prefix in out {
                for option in options {
                    next.append(prefix.isEmpty ? option : "\(prefix) \(option)")
                    if next.count >= 8 { break }
                }
                if next.count >= 8 { break }
            }
            out = next
        }
        return deduplicated(out.filter { !$0.isEmpty })
    }

    /// How an extension can be said: the aliases first, then letter by letter.
    ///
    /// The letter-by-letter form is only generated up to four letters, because "s w i f t"
    /// is not a thing anybody says and every generated shape competes for the same cap.
    static func extensionPhrases(for ext: String) -> [String] {
        var out = extensionAliases[ext] ?? [ext]
        if ext.count >= 2, ext.count <= 4, ext.allSatisfy({ $0.isLetter }) {
            out.append(ext.map(String.init).joined(separator: " "))
        }
        return deduplicated(out)
    }

    /// The same list as word sequences, for the aligner.
    static func extensionSequences(for ext: String) -> [[String]] {
        extensionPhrases(for: ext).map { $0.split(separator: " ").map(String.init) }
    }

    /// A path segment as it is said: itself, then whatever the alias table expands it to.
    static func segmentPhrases(for segment: String) -> [String] {
        let key = segment.lowercased()
        var out = [key]
        out.append(contentsOf: segmentAliases[key] ?? [])
        return deduplicated(out)
    }

    static func deduplicated(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

// MARK: - Alignment helpers

extension SpokenForms {
    /// The earliest run of unconsumed spoken tokens that reproduces one of `sequences`.
    ///
    /// Positions are the outer loop so "earliest" means earliest in the sentence rather than
    /// earliest in the priority list; the priority list only decides which of two renderings
    /// wins at the *same* position.
    static func firstRun(
        of sequences: [[String]],
        in kept: [String],
        range: Range<Int>,
        consumed: [Bool]
    ) -> Range<Int>? {
        for start in range where !consumed[start] {
            for sequence in sequences where !sequence.isEmpty {
                guard start + sequence.count <= range.upperBound else { continue }
                var ok = true
                for offset in sequence.indices {
                    let i = start + offset
                    if consumed[i] || kept[i] != sequence[offset] {
                        ok = false
                        break
                    }
                }
                if ok { return start..<(start + sequence.count) }
            }
        }
        return nil
    }

    /// The earliest unconsumed token that sounds like the name token, and what it is worth.
    ///
    /// Takes the name token's key rather than computing it, and reads the heard tokens' keys
    /// off `Heard`. Both were recomputed per call — the name's once per window, the
    /// transcript's once per window per name token — and a Double Metaphone key is the most
    /// expensive step in the whole score.
    ///
    /// - Parameter key: nil below three characters, which is the same refusal the old code
    ///   spelled as an early return: every two-letter token is phonetically near every other
    ///   one, and a prefix rule on them matches on a single character. Short tokens match
    ///   exactly, through `firstRun`, or not at all.
    static func firstApproximate(
        of lowered: String,
        key: PhoneticKey?,
        in heard: Heard,
        range: Range<Int>,
        consumed: [Bool]
    ) -> (Int, Double)? {
        guard let key else { return nil }
        let kept = heard.kept

        for i in range where !consumed[i] {
            let candidate = kept[i]
            guard let candidateKey = heard.keys[i] else { continue }
            if key.matches(candidateKey) { return (i, 0.9) }

            // A bare "three shared characters" rule scores login/logout at 0.8 and then
            // hands the user a confident tag on the opposite function — the exact failure
            // the phonetic choice above is meant to avoid. Requiring the shared prefix to
            // cover 70% of the longer token keeps handler/handle and test/tests while
            // rejecting login/logout, and the arithmetic is integer so the port cannot
            // disagree about a rounding step.
            let shared = sharedPrefixLength(candidate, lowered)
            guard shared >= 3 else { continue }
            let longest = max(candidate.count, lowered.count)
            if shared * 10 >= longest * 7 { return (i, 0.8) }
        }
        return nil
    }

    static func sharedPrefixLength(_ a: String, _ b: String) -> Int {
        var count = 0
        var i = a.startIndex
        var j = b.startIndex
        while i < a.endIndex, j < b.endIndex, a[i] == b[j] {
            count += 1
            i = a.index(after: i)
            j = b.index(after: j)
        }
        return count
    }

    /// True when `word` is how some *other* extension is said. The candidate's own
    /// extension is checked first by the caller, so "typescript" against a .ts file never
    /// reaches here even though it also aliases .tsx.
    static func namesSomeOtherExtension(_ word: String, than ext: String?) -> Bool {
        // Only report it when the candidate's own extension does not claim the same
        // word, or "typescript" beside a .tsx file would read as naming .ts.
        if let ext, extensionAliases[ext]?.contains(word) == true { return false }
        return extensionClaimants[word]?.contains { $0 != ext } == true
    }
}

// MARK: - Double Metaphone

/// Philips' 2000 revision, transliterated rather than adapted.
///
/// Written out by hand instead of taken from a package because this target has no
/// dependencies by design — it is the half of the app CI can build — and because the C#
/// port has to produce the same keys character for character. A library on one side and a
/// different library on the other is two algorithms wearing one name.
///
/// The word is uppercased ASCII letters only before it arrives here, so the branches that
/// test for a trailing space in the original ("VAN ", "SAN ") are unreachable in this
/// codebase. They are kept anyway: deleting them would make a future port that feeds whole
/// names through this function disagree with this one, and a rule that never fires costs
/// nothing.
enum DoubleMetaphone {
    static func encode(_ chars: [Character]) -> SpokenForms.PhoneticKey {
        var primary = ""
        var secondary = ""
        var hasAlternate = false
        let length = chars.count
        let last = length - 1

        func charAt(_ index: Int) -> Character {
            guard index >= 0, index < length else { return "\0" }
            return chars[index]
        }

        func stringAt(_ start: Int, _ count: Int, _ values: [String]) -> Bool {
            guard start >= 0, start + count <= length else { return false }
            let slice = String(chars[start..<(start + count)])
            return values.contains(slice)
        }

        func isVowel(_ c: Character) -> Bool {
            c == "A" || c == "E" || c == "I" || c == "O" || c == "U" || c == "Y"
        }

        func add(_ p: String, _ s: String) {
            primary += p
            secondary += s
            if p != s { hasAlternate = true }
        }

        // A W, a K, a CZ or a WITZ is the signal that Slavic and Germanic pronunciation
        // rules apply, and several branches below read differently because of it.
        let word = String(chars)
        let slavoGermanic = word.contains("W") || word.contains("K")
            || word.contains("CZ") || word.contains("WITZ")

        var current = 0
        // Silent first letters, plus the initial X that is said as an S ("Xavier").
        if stringAt(0, 2, ["GN", "KN", "PN", "WR", "PS"]) { current = 1 }
        if charAt(0) == "X" {
            add("S", "S")
            current = 1
        }

        while current < length {
            switch charAt(current) {
            case "A", "E", "I", "O", "U", "Y":
                if current == 0 { add("A", "A") }
                current += 1

            case "B":
                add("P", "P")
                current += charAt(current + 1) == "B" ? 2 : 1

            case "C":
                current = encodeC(
                    chars, current, length, last, slavoGermanic,
                    charAt, stringAt, isVowel, add
                )

            case "D":
                if stringAt(current, 2, ["DG"]) {
                    if stringAt(current + 2, 1, ["I", "E", "Y"]) {
                        add("J", "J")
                        current += 3
                    } else {
                        add("TK", "TK")
                        current += 2
                    }
                } else if stringAt(current, 2, ["DT", "DD"]) {
                    add("T", "T")
                    current += 2
                } else {
                    add("T", "T")
                    current += 1
                }

            case "F":
                add("F", "F")
                current += charAt(current + 1) == "F" ? 2 : 1

            case "G":
                current = encodeG(
                    chars, current, length, last, slavoGermanic,
                    charAt, stringAt, isVowel, add
                )

            case "H":
                // Only pronounced between two vowels, or at the start before one.
                if (current == 0 || isVowel(charAt(current - 1))), isVowel(charAt(current + 1)) {
                    add("H", "H")
                    current += 2
                } else {
                    current += 1
                }

            case "J":
                current = encodeJ(
                    chars, current, length, last, slavoGermanic,
                    charAt, stringAt, isVowel, add
                )

            case "K":
                add("K", "K")
                current += charAt(current + 1) == "K" ? 2 : 1

            case "L":
                add("L", "L")
                current += charAt(current + 1) == "L" ? 2 : 1

            case "M":
                // The silent B of "thumb"/"dumber": UMB at the end, or before ER.
                let dumb = stringAt(current - 1, 3, ["UMB"])
                    && (current + 1 == last || stringAt(current + 2, 2, ["ER"]))
                add("M", "M")
                current += (dumb || charAt(current + 1) == "M") ? 2 : 1

            case "N":
                add("N", "N")
                current += charAt(current + 1) == "N" ? 2 : 1

            case "P":
                if charAt(current + 1) == "H" {
                    add("F", "F")
                    current += 2
                } else {
                    add("P", "P")
                    current += stringAt(current + 1, 1, ["P", "B"]) ? 2 : 1
                }

            case "Q":
                add("K", "K")
                current += charAt(current + 1) == "Q" ? 2 : 1

            case "R":
                // French "Rogier": the final R goes quiet on the alternate key only.
                if current == last, !slavoGermanic, stringAt(current - 2, 2, ["IE"]),
                   !stringAt(current - 4, 2, ["ME", "MA"]) {
                    add("", "R")
                } else {
                    add("R", "R")
                }
                current += charAt(current + 1) == "R" ? 2 : 1

            case "S":
                current = encodeS(
                    chars, current, length, last, slavoGermanic,
                    charAt, stringAt, isVowel, add
                )

            case "T":
                if stringAt(current, 4, ["TION"]) {
                    add("X", "X")
                    current += 3
                } else if stringAt(current, 3, ["TIA", "TCH"]) {
                    add("X", "X")
                    current += 3
                } else if stringAt(current, 2, ["TH"]) || stringAt(current, 3, ["TTH"]) {
                    if stringAt(current + 2, 2, ["OM", "AM"])
                        || stringAt(0, 4, ["VAN ", "VON "]) || stringAt(0, 3, ["SCH"]) {
                        add("T", "T")
                    } else {
                        // "0" is the algorithm's spelling of theta, not a digit.
                        add("0", "T")
                    }
                    current += 2
                } else {
                    add("T", "T")
                    current += stringAt(current + 1, 1, ["T", "D"]) ? 2 : 1
                }

            case "V":
                add("F", "F")
                current += charAt(current + 1) == "V" ? 2 : 1

            case "W":
                current = encodeW(
                    chars, current, length, last, slavoGermanic,
                    charAt, stringAt, isVowel, add
                )

            case "X":
                // Silent in the French endings, "breaux" and "faux".
                if !(current == last
                    && (stringAt(current - 3, 3, ["IAU", "EAU"])
                        || stringAt(current - 2, 2, ["AU", "OU"]))) {
                    add("KS", "KS")
                }
                current += stringAt(current + 1, 1, ["C", "X"]) ? 2 : 1

            case "Z":
                if charAt(current + 1) == "H" {
                    add("J", "J")
                    current += 2
                } else {
                    if stringAt(current + 1, 2, ["ZO", "ZI", "ZA"])
                        || (slavoGermanic && current > 0 && charAt(current - 1) != "T") {
                        add("S", "TS")
                    } else {
                        add("S", "S")
                    }
                    current += charAt(current + 1) == "Z" ? 2 : 1
                }

            default:
                current += 1
            }
        }

        return SpokenForms.PhoneticKey(
            primary: String(primary.prefix(4)),
            alternate: hasAlternate ? String(secondary.prefix(4)) : nil
        )
    }

    // The four letters whose rules do not fit on one screen get a function each, so the
    // main switch stays readable as a map of the alphabet.

    private static func encodeC(
        _ chars: [Character], _ current: Int, _ length: Int, _ last: Int, _ slavoGermanic: Bool,
        _ charAt: (Int) -> Character, _ stringAt: (Int, Int, [String]) -> Bool,
        _ isVowel: (Character) -> Bool, _ add: (String, String) -> Void
    ) -> Int {
        if current > 1, !isVowel(charAt(current - 2)), stringAt(current - 1, 3, ["ACH"]),
           charAt(current + 2) != "I",
           charAt(current + 2) != "E" || stringAt(current - 2, 6, ["BACHER", "MACHER"]) {
            add("K", "K")
            return current + 2
        }
        if current == 0, stringAt(current, 6, ["CAESAR"]) {
            add("S", "S")
            return current + 2
        }
        if stringAt(current, 4, ["CHIA"]) {
            add("K", "K")
            return current + 2
        }
        if stringAt(current, 2, ["CH"]) {
            if current > 0, stringAt(current, 4, ["CHAE"]) {
                add("K", "X")
                return current + 2
            }
            if current == 0,
               stringAt(current + 1, 5, ["HARAC", "HARIS"])
                   || stringAt(current + 1, 3, ["HOR", "HYM", "HIA", "HEM"]),
               !stringAt(0, 5, ["CHORE"]) {
                add("K", "K")
                return current + 2
            }
            if stringAt(0, 4, ["VAN ", "VON "]) || stringAt(0, 3, ["SCH"])
                || stringAt(current - 2, 6, ["ORCHES", "ARCHIT", "ORCHID"])
                || stringAt(current + 2, 1, ["T", "S"])
                || ((stringAt(current - 1, 1, ["A", "O", "U", "E"]) || current == 0)
                    && stringAt(current + 2, 1, ["L", "R", "N", "M", "B", "H", "F", "V", "W", " "])) {
                add("K", "K")
                return current + 2
            }
            if current > 0 {
                if stringAt(0, 2, ["MC"]) { add("K", "K") } else { add("X", "K") }
            } else {
                add("X", "X")
            }
            return current + 2
        }
        if stringAt(current, 2, ["CZ"]), !stringAt(current - 2, 4, ["WICZ"]) {
            add("S", "X")
            return current + 2
        }
        if stringAt(current + 1, 3, ["CIA"]) {
            add("X", "X")
            return current + 3
        }
        if stringAt(current, 2, ["CC"]), !(current == 1 && charAt(0) == "M") {
            if stringAt(current + 2, 1, ["I", "E", "H"]), !stringAt(current + 2, 2, ["HU"]) {
                if (current == 1 && charAt(current - 1) == "A")
                    || stringAt(current - 1, 5, ["UCCEE", "UCCES"]) {
                    add("KS", "KS")
                } else {
                    add("X", "X")
                }
                return current + 3
            }
            add("K", "K")
            return current + 2
        }
        if stringAt(current, 2, ["CK", "CG", "CQ"]) {
            add("K", "K")
            return current + 2
        }
        if stringAt(current, 2, ["CI", "CE", "CY"]) {
            if stringAt(current, 3, ["CIO", "CIE", "CIA"]) { add("S", "X") } else { add("S", "S") }
            return current + 2
        }

        add("K", "K")
        if stringAt(current + 1, 2, [" C", " Q", " G"]) { return current + 3 }
        if stringAt(current + 1, 1, ["C", "K", "Q"]), !stringAt(current + 1, 2, ["CE", "CI"]) {
            return current + 2
        }
        return current + 1
    }

    private static func encodeG(
        _ chars: [Character], _ current: Int, _ length: Int, _ last: Int, _ slavoGermanic: Bool,
        _ charAt: (Int) -> Character, _ stringAt: (Int, Int, [String]) -> Bool,
        _ isVowel: (Character) -> Bool, _ add: (String, String) -> Void
    ) -> Int {
        if charAt(current + 1) == "H" {
            if current > 0, !isVowel(charAt(current - 1)) {
                add("K", "K")
                return current + 2
            }
            if current == 0 {
                if charAt(current + 2) == "I" { add("J", "J") } else { add("K", "K") }
                return current + 2
            }
            // Parker's rule: the GH of "hugh" and "bright" is silent.
            if (current > 1 && stringAt(current - 2, 1, ["B", "H", "D"]))
                || (current > 2 && stringAt(current - 3, 1, ["B", "H", "D"]))
                || (current > 3 && stringAt(current - 4, 1, ["B", "H"])) {
                return current + 2
            }
            if current > 2, charAt(current - 1) == "U",
               stringAt(current - 3, 1, ["C", "G", "L", "R", "T"]) {
                add("F", "F")
            } else if current > 0, charAt(current - 1) != "I" {
                add("K", "K")
            }
            return current + 2
        }

        if charAt(current + 1) == "N" {
            if current == 1, isVowel(charAt(0)), !slavoGermanic {
                add("KN", "N")
            } else if !stringAt(current + 2, 2, ["EY"]), charAt(current + 1) != "Y", !slavoGermanic {
                add("N", "KN")
            } else {
                add("KN", "KN")
            }
            return current + 2
        }

        if stringAt(current + 1, 2, ["LI"]), !slavoGermanic {
            add("KL", "L")
            return current + 2
        }

        if current == 0,
           charAt(current + 1) == "Y"
               || stringAt(current + 1, 2, ["ES", "EP", "EB", "EL", "EY", "IB", "IL", "IN", "IE", "EI", "ER"]) {
            add("K", "J")
            return current + 2
        }

        if stringAt(current + 1, 2, ["ER"]) || charAt(current + 1) == "Y",
           !stringAt(0, 6, ["DANGER", "RANGER", "MANGER"]),
           !stringAt(current - 1, 1, ["E", "I"]),
           !stringAt(current - 1, 3, ["RGY", "OGY"]) {
            add("K", "J")
            return current + 2
        }

        if stringAt(current + 1, 1, ["E", "I", "Y"]) || stringAt(current - 1, 4, ["AGGI", "OGGI"]) {
            if stringAt(0, 4, ["VAN ", "VON "]) || stringAt(0, 3, ["SCH"])
                || stringAt(current + 1, 2, ["ET"]) {
                add("K", "K")
            } else if stringAt(current + 1, 4, ["IER "]) {
                add("J", "J")
            } else {
                add("J", "K")
            }
            return current + 2
        }

        add("K", "K")
        return current + (charAt(current + 1) == "G" ? 2 : 1)
    }

    private static func encodeJ(
        _ chars: [Character], _ current: Int, _ length: Int, _ last: Int, _ slavoGermanic: Bool,
        _ charAt: (Int) -> Character, _ stringAt: (Int, Int, [String]) -> Bool,
        _ isVowel: (Character) -> Bool, _ add: (String, String) -> Void
    ) -> Int {
        // Spanish: "jose" and anything after "san " take an H sound.
        if stringAt(current, 4, ["JOSE"]) || stringAt(0, 4, ["SAN "]) {
            if (current == 0 && charAt(current + 4) == " ") || stringAt(0, 4, ["SAN "]) {
                add("H", "H")
            } else {
                add("J", "H")
            }
            return current + 1
        }

        if current == 0 {
            add("J", "A")
        } else if isVowel(charAt(current - 1)), !slavoGermanic,
                  charAt(current + 1) == "A" || charAt(current + 1) == "O" {
            add("J", "H")
        } else if current == last {
            add("J", "")
        } else if !stringAt(current + 1, 1, ["L", "T", "K", "S", "N", "M", "B", "Z"]),
                  !stringAt(current - 1, 1, ["S", "K", "L"]) {
            add("J", "J")
        }
        return current + (charAt(current + 1) == "J" ? 2 : 1)
    }

    private static func encodeS(
        _ chars: [Character], _ current: Int, _ length: Int, _ last: Int, _ slavoGermanic: Bool,
        _ charAt: (Int) -> Character, _ stringAt: (Int, Int, [String]) -> Bool,
        _ isVowel: (Character) -> Bool, _ add: (String, String) -> Void
    ) -> Int {
        // The silent S of "island" and "carlisle".
        if stringAt(current - 1, 3, ["ISL", "YSL"]) { return current + 1 }

        if current == 0, stringAt(current, 5, ["SUGAR"]) {
            add("X", "S")
            return current + 1
        }

        if stringAt(current, 2, ["SH"]) {
            if stringAt(current + 1, 4, ["HEIM", "HOEK", "HOLM", "HOLZ"]) {
                add("S", "S")
            } else {
                add("X", "X")
            }
            return current + 2
        }

        if stringAt(current, 3, ["SIO", "SIA"]) || stringAt(current, 4, ["SIAN"]) {
            if slavoGermanic { add("S", "S") } else { add("S", "X") }
            return current + 3
        }

        if (current == 0 && stringAt(current + 1, 1, ["M", "N", "L", "W"]))
            || stringAt(current + 1, 1, ["Z"]) {
            add("S", "X")
            return current + (stringAt(current + 1, 1, ["Z"]) ? 2 : 1)
        }

        if stringAt(current, 2, ["SC"]) {
            if charAt(current + 2) == "H" {
                if stringAt(current + 3, 2, ["OO", "ER", "EN", "UY", "ED", "EM"]) {
                    if stringAt(current + 3, 2, ["ER", "EN"]) { add("X", "SK") } else { add("SK", "SK") }
                } else if current == 0, !isVowel(charAt(3)), charAt(3) != "W" {
                    add("X", "S")
                } else {
                    add("X", "X")
                }
            } else if stringAt(current + 2, 1, ["I", "E", "Y"]) {
                add("S", "S")
            } else {
                add("SK", "SK")
            }
            return current + 3
        }

        // French "resnais": a final S after AI or OI is silent on the primary key.
        if current == last, stringAt(current - 2, 2, ["AI", "OI"]) {
            add("", "S")
        } else {
            add("S", "S")
        }
        return current + (stringAt(current + 1, 1, ["S", "Z"]) ? 2 : 1)
    }

    private static func encodeW(
        _ chars: [Character], _ current: Int, _ length: Int, _ last: Int, _ slavoGermanic: Bool,
        _ charAt: (Int) -> Character, _ stringAt: (Int, Int, [String]) -> Bool,
        _ isVowel: (Character) -> Bool, _ add: (String, String) -> Void
    ) -> Int {
        if stringAt(current, 2, ["WR"]) {
            add("R", "R")
            return current + 2
        }

        if current == 0, isVowel(charAt(current + 1)) || stringAt(current, 2, ["WH"]) {
            if isVowel(charAt(current + 1)) { add("A", "F") } else { add("A", "A") }
            return current + 1
        }

        // "Arnow" has to be able to meet "Arnoff", which is what the F alternate is for.
        if (current == last && isVowel(charAt(current - 1)))
            || stringAt(current - 1, 5, ["EWSKI", "EWSKY", "OWSKI", "OWSKY"])
            || stringAt(0, 3, ["SCH"]) {
            add("", "F")
            return current + 1
        }

        if stringAt(current, 4, ["WICZ", "WITZ"]) {
            add("TS", "FX")
            return current + 4
        }

        return current + 1
    }
}
