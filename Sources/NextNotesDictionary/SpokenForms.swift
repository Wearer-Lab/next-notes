import Foundation

/// The two halves of turning a name a person can see into a name a person can say.
///
/// The design tension is that ASR gives us words and the screen gives us identifiers, and
/// neither side can be moved to the other. "loginHandler.tsx" is never what comes out of a
/// microphone, and "the login handler file" is never what is on the tab. So this type
/// generates the spoken shapes a name could take and scores a heard phrase against a
/// candidate (used to decide which of 200 harvested names are worth putting in front of a
/// model at all). Of those two halves only the scoring has a production caller today:
/// `biasPhrase(for:)` builds the engine's phrase from the same machinery without going through
/// `variants(of:)`, and the prompt's grounding list prints the real names verbatim rather than
/// spoken shapes of them. `variants` is pinned by the vectors and is what the Windows port
/// will be written against — said plainly here rather than left to read as a shipped seam. It
/// deliberately never *rewrites* text: resolution is the cleanup pass's job, because only
/// the model can see whether the sentence was actually referring to a file. Note the
/// asymmetry that follows from that — a wrong score costs a name in a list, where a wrong
/// rewrite costs the user a word they said.
///
/// This is a separate concern from `DictionaryCorrector`, and the split is not cosmetic.
/// The dictionary knows a finite set of pairs the user typed, and it *applies* them: a rule
/// either fires or it does not, and firing means the text changes. Here nothing is known in
/// advance — the vocabulary is whatever happened to be on screen half a second ago, most of
/// it irrelevant — and nothing is applied. Putting screen names into the dictionary's
/// machinery would mean either a regex per harvested name (200 regexes rewriting the user's
/// words on a guess) or a dictionary that silently grows every time somebody opens a
/// sidebar. Ranking and rewriting want opposite defaults, so they are two files.
///
/// Like `DictionaryCorrector`, this is a cross-platform contract: every constant, every
/// ordering rule and the scoring arithmetic are API rather than implementation detail, and
/// `shared/spoken-forms-test-vectors.json` is the specification both sides must satisfy.
/// Recorded honestly, per this repo's convention of writing gaps down rather than letting
/// the two implementations drift in silence: **the Windows side has no counterpart yet.**
/// There is no `SpokenForms.cs` under `windows/` and no C# runner for these vectors, so
/// today the file pins one implementation instead of holding two in agreement. It is
/// written as a contract anyway because retrofitting a contract onto a shipped heuristic is
/// how the dictionary nearly diverged, and because the vectors are what the port will be
/// written against when it exists.
///
/// Foundation only, on purpose: this target is the one CI can build, so anything that
/// reaches for AppKit, the accessibility API or `Speech` moves the logic somewhere no test
/// ever runs.
public enum SpokenForms {

    // MARK: - Tuning constants (part of the contract; the C# port copies these values)

    /// At or above this, a caller may treat the name as the thing that was said.
    public static let confidentScore: Double = 0.72

    /// At or above this, the name is worth showing the model but not worth spending ASR
    /// bias budget on. Below it, the name is noise and is dropped.
    public static let plausibleScore: Double = 0.55

    /// Maximum variants returned for one name. A cap rather than "all of them" because the
    /// caller's real budget is the prompt, and variants past the first handful are shapes
    /// nobody says.
    public static let variantLimit = 24

    /// How many harvested names may join the ASR bias list. See `mergedBiasPhrases`.
    public static let harvestedBiasShare = 10

    // MARK: - Tokenizing

    /// One word of a spoken phrase, with where it came from.
    ///
    /// Offsets are UTF-16 so the C# port is a transliteration rather than a translation —
    /// `String.Index` has no counterpart there and byte offsets disagree on anything
    /// non-ASCII.
    public struct SpokenToken: Sendable, Hashable, Codable {
        /// Lowercased, punctuation stripped, never empty.
        public let text: String
        /// UTF-16 offset into the string passed in.
        public let start: Int
        /// UTF-16 length in that string. This is the length of the *original* span, which is
        /// not always `text.utf16.count`: lowercasing "İ" produces two scalars where the
        /// source had one, and a caller highlighting the phrase needs the source's span.
        public let length: Int

        public init(text: String, start: Int, length: Int) {
            self.text = text
            self.start = start
            self.length = length
        }
    }

    /// Splits a heard phrase into comparable words. Lowercases, drops punctuation, keeps
    /// digit runs whole, and drops nothing else — filler removal happens in `score`, where
    /// it can be counted.
    ///
    /// Scalar scanning rather than `NSRegularExpression`: the port has to agree character
    /// for character, and two regex engines agreeing on what `\w` means across scripts is a
    /// bet nobody should take. A letter run and a digit run are separate tokens, so "v2"
    /// heard as one word still lines up with the two tokens `tokens(of:)` finds in "v2".
    public static func tokenize(spoken: String) -> [SpokenToken] {
        var tokens: [SpokenToken] = []
        var current = String.UnicodeScalarView()
        var currentStart = 0
        var currentLength = 0
        var currentIsDigit = false
        var offset = 0

        func flush() {
            guard !current.isEmpty else { return }
            // `lowercased()` here is Unicode default case mapping with no locale attached.
            // The C# port must use `ToLowerInvariant()`, not `ToLower()`, or a machine set to
            // Turkish lowercases "I" to a dotless ı and every key containing an I diverges.
            tokens.append(SpokenToken(
                text: String(current).lowercased(),
                start: currentStart,
                length: currentLength
            ))
            current = String.UnicodeScalarView()
            currentLength = 0
        }

        for scalar in spoken.unicodeScalars {
            let width = scalar.value > 0xFFFF ? 2 : 1
            let isDigit = Self.isASCIIDigit(scalar)
            let isLetter = scalar.properties.isAlphabetic

            if isDigit || isLetter {
                if !current.isEmpty && isDigit != currentIsDigit { flush() }
                if current.isEmpty {
                    currentStart = offset
                    currentIsDigit = isDigit
                }
                current.append(scalar)
                currentLength += width
            } else {
                flush()
            }
            offset += width
        }
        flush()

        return tokens
    }

    /// Splits an identifier into its semantic words: camelCase, snake_case, kebab-case,
    /// dots, slashes and digit boundaries. An acronym run stays one token ("APIClient"
    /// yields ["API", "Client"]), because the run is what carries the two pronunciations.
    ///
    /// Case is preserved — unlike `tokenize`, which lowercases. It has to be: the only
    /// evidence that "API" is spoken letter by letter and "Api" is not is the casing, and
    /// `biasPhrase` needs it back to write "API client" rather than "api client".
    public static func tokens(of name: String) -> [String] {
        var out: [String] = []
        var current: [Character] = []
        let chars = Array(name)

        func flush() {
            if !current.isEmpty {
                out.append(String(current))
                current = []
            }
        }

        for (i, c) in chars.enumerated() {
            guard c.isLetter || Self.isASCIIDigit(c) else {
                flush()
                continue
            }

            if let previous = current.last {
                let wasDigit = Self.isASCIIDigit(previous)
                let isDigit = Self.isASCIIDigit(c)
                // The third clause is the acronym rule: inside a run of capitals, the break
                // goes *before* the capital that starts a lowercase word, so "APIClient" is
                // API + Client and not APIC + lient.
                let boundary = wasDigit != isDigit
                    || (previous.isLowercase && c.isUppercase)
                    || (previous.isUppercase && c.isUppercase
                        && i + 1 < chars.count && chars[i + 1].isLowercase)
                if boundary { flush() }
            }
            current.append(c)
        }
        flush()

        return out
    }

    /// The last path segment. Everything user-facing works on this: the tab says
    /// "login.ts" and the person says "login dot ts".
    public static func basename(of name: String) -> String {
        let segments = Self.allSegments(of: name)
        return segments.last ?? ""
    }

    /// Path segments before the basename, in order, `/` and `\` both treated as separators.
    public static func pathSegments(of name: String) -> [String] {
        let segments = Self.allSegments(of: name)
        return segments.isEmpty ? [] : Array(segments.dropLast())
    }

    /// The extension without its dot, lowercased; nil when there is none or when the dot
    /// is leading (".gitignore" has no extension, it has a name).
    ///
    /// The suffix must also be alphanumeric and contain at least one letter, which is what
    /// keeps "v1.2.3" from claiming an extension of "3" and then scoring every phrase that
    /// says "three" as having named it. "archive.7z" still works, because the rule is "has a
    /// letter", not "starts with one".
    public static func fileExtension(of name: String) -> String? {
        let base = basename(of: name)
        guard let dot = base.lastIndex(of: "."), dot != base.startIndex else { return nil }

        let suffix = base[base.index(after: dot)...]
        guard !suffix.isEmpty else { return nil }
        guard suffix.allSatisfy({ $0.isLetter || Self.isASCIIDigit($0) }) else { return nil }
        guard suffix.contains(where: { $0.isLetter }) else { return nil }

        return suffix.lowercased()
    }

    // MARK: - Alias tables (public so the vectors can pin them and the port can copy them)

    /// How an extension is said out loud. Both the letters and the language.
    ///
    /// "jason" is in there on purpose: it is what ASR produces for "json" more often than
    /// "json" is.
    public static let extensionAliases: [String: [String]] = [
        "py": ["py", "python"],
        "ts": ["ts", "typescript"],
        "tsx": ["tsx", "typescript"],
        "jsx": ["jsx", "javascript"],
        "js": ["js", "javascript"],
        "md": ["md", "markdown"],
        "swift": ["swift"],
        "json": ["json", "jason"],
        "yml": ["yml", "yaml"],
        "yaml": ["yaml", "yml"],
    ]

    /// The inverse of the same contract table, queried for every unmatched word
    /// of a scoring window. Keep all claimants: aliases such as "typescript"
    /// belong to more than one extension.
    static let extensionClaimants: [String: Set<String>] = {
        var claims: [String: Set<String>] = [:]
        for (ext, aliases) in extensionAliases {
            for word in [ext] + aliases { claims[word, default: []].insert(ext) }
        }
        return claims
    }()

    /// How a path segment is said out loud. Scoped to path segments rather than applied to
    /// every token, because "config" inside a name is usually the word and not an
    /// abbreviation anybody expands.
    public static let segmentAliases: [String: [String]] = [
        "src": ["source"],
        "lib": ["library"],
        "docs": ["documentation"],
        "pkg": ["package"],
        "img": ["image", "images"],
        "utils": ["utilities"],
        "config": ["configuration"],
        "tmp": ["temp", "temporary"],
    ]

    /// Words that carry no identifying information in a spoken file reference and are
    /// discarded before scoring.
    ///
    /// "dot" and "slash" are here rather than in the tokenizer because they are separators
    /// when spoken between words and filler when spoken anywhere else, and only the
    /// alignment can tell which.
    ///
    /// The cost is real and worth stating: a name whose own token *is* a filler word loses
    /// that token's slot. "fileStore.ts" heard as "the file store" scores 0.5 for coverage
    /// rather than 1.0, because "file" was thrown away before the walk. Making the drop
    /// conditional on the candidate would fix it and would also make the dropped count
    /// depend on which candidate is being scored, which is exactly the kind of asymmetry
    /// that a second implementation gets subtly wrong.
    ///
    /// One entry is in the set but exempt from the drop, and `score` says so where it does
    /// it: "a" survives, because a spelled-out acronym arrives as "a p i" and dropping the
    /// article would take the A of API with it.
    public static let spokenFiller: Set<String> = [
        "the", "a", "an", "my", "our", "that", "this", "file", "folder", "directory",
        "open", "in", "into", "from", "of", "called", "named", "dot", "slash",
    ]

    /// Names too common to spend bias budget on.
    ///
    /// Priming an ASR model with "index" cannot help — it already knows the word — and every
    /// slot spent here is a slot the user's own dictionary does not get.
    public static let commonNames: Set<String> = [
        "index", "main", "app", "test", "tests", "readme", "utils", "util", "config",
        "package", "types", "styles", "setup", "init", "api", "data", "view", "model",
    ]

    // MARK: - Variant generation

    /// Every plausible spoken shape of `name`, most likely first, deduplicated
    /// case-insensitively, capped at `limit`.
    ///
    /// Ordering is part of the contract, because callers truncate: the no-extension form
    /// comes first, then the forms that name the extension, then the path-carrying ones —
    /// the common case is "login handler dot tsx", not "source auth login handler", and a
    /// bare "login handler" is commoner still. Within the extension group the spelled-out
    /// aliases come before the letter-by-letter rendering, so "login handler typescript"
    /// outranks "login handler t s x". For an acronym run both pronunciations are emitted —
    /// "APIClient.swift" gives "a p i client" and "api client" — because ASR picks one and
    /// we cannot know which. Digit runs are emitted twice: digit-by-digit ("v two",
    /// "four oh four") and as a whole number ("four hundred four").
    public static func variants(of name: String, limit: Int = variantLimit) -> [String] {
        guard limit > 0 else { return [] }

        let base = basename(of: name)
        let ext = fileExtension(of: base)
        let stemTokens = tokens(of: Self.stem(of: base, extension: ext))
        guard !stemTokens.isEmpty else { return [] }

        let stems = Self.phrases(for: stemTokens)
        guard let primaryStem = stems.first else { return [] }

        var out: [String] = []
        var seen = Set<String>()

        func add(_ phrase: String) {
            let trimmed = phrase.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, out.count < limit else { return }
            guard seen.insert(trimmed.lowercased()).inserted else { return }
            out.append(trimmed)
        }

        // Group one: the basename with the extension left unsaid.
        for stem in stems { add(stem) }

        // Group two: the basename with the extension said.
        if let ext {
            for stem in stems {
                for spokenExt in Self.extensionPhrases(for: ext) {
                    add("\(stem) \(spokenExt)")
                }
            }
        }

        // Group three: path context, nearest first. Only the primary stem rendering takes
        // part — a path form of the second-choice pronunciation of an acronym is a shape
        // nobody has ever said, and it would push a real variant off the end of the cap.
        let segments = pathSegments(of: name)
        if let parent = segments.last {
            for spokenParent in Self.segmentPhrases(for: parent) {
                add("\(spokenParent) \(primaryStem)")
            }
            if let ext, let spokenExt = Self.extensionPhrases(for: ext).first {
                add("\(Self.segmentPhrases(for: parent)[0]) \(primaryStem) \(spokenExt)")
            }
        }
        if segments.count >= 2 {
            let literal = segments.map { Self.segmentPhrases(for: $0)[0] }
            add("\(literal.joined(separator: " ")) \(primaryStem)")
            let aliased = segments.map { Self.segmentPhrases(for: $0).last ?? $0 }
            add("\(aliased.joined(separator: " ")) \(primaryStem)")
        }

        return out
    }

    /// The single form to hand a speech engine as a contextual string, or nil when the name
    /// should not spend bias budget: fewer than 4 characters after joining, or a single
    /// token that is in `commonNames`.
    ///
    /// One form rather than all of them because `DictionaryCorrector.biasLimit` is 40 and
    /// the comment above it records what a long list does to these models on quiet audio.
    /// Casing is preserved for acronym runs ("API client") and lowercased elsewhere.
    ///
    /// The extension is left off. "login handler" is what primes the acoustic model; adding
    /// "tsx" spends the slot on a token the engine will write as letters anyway.
    public static func biasPhrase(for name: String) -> String? {
        let base = basename(of: name)
        let ext = fileExtension(of: base)
        let stemTokens = tokens(of: Self.stem(of: base, extension: ext))
        guard !stemTokens.isEmpty else { return nil }

        let phrase = stemTokens
            .map { Self.isAllUppercase($0) ? $0 : $0.lowercased() }
            .joined(separator: " ")

        guard phrase.count >= 4 else { return nil }
        if stemTokens.count == 1, commonNames.contains(stemTokens[0].lowercased()) { return nil }

        return phrase
    }

    // MARK: - Phonetics

    /// A Double Metaphone key pair. Two keys, not one, because English spellings of the
    /// same sound branch — and the branch is exactly where mishearing happens.
    public struct PhoneticKey: Sendable, Hashable, Codable {
        public let primary: String
        public let alternate: String?

        public init(primary: String, alternate: String?) {
            self.primary = primary
            self.alternate = alternate
        }

        /// True when either key of one matches either key of the other.
        public func matches(_ other: PhoneticKey) -> Bool {
            guard !primary.isEmpty, !other.primary.isEmpty else { return false }
            if primary == other.primary || primary == other.alternate { return true }
            guard let alternate else { return false }
            return alternate == other.primary || alternate == other.alternate
        }
    }

    /// Double Metaphone (Philips' 2000 revision), keys truncated to 4 characters.
    ///
    /// Double Metaphone rather than Soundex or an edit distance: Soundex keys the first
    /// letter, so "cache"/"kash" never meet, and edit distance on short identifiers rates
    /// "login"/"logout" as close as "login"/"log in". The alternate key is what carries the
    /// cases that actually bite here — initial X, CH as K or X, GN, and Slavic-vs-Germanic
    /// J. It is spelled out in the vectors token by token, because a port that disagrees on
    /// one letter disagrees on every score downstream of it.
    ///
    /// A token with no letters at all — a digit run — keys to itself uppercased with no
    /// alternate, so "404" and "404" match and "404" and "405" do not. Sounding out digits
    /// is the variant generator's job, not this one's.
    public static func phoneticKey(for token: String) -> PhoneticKey {
        let letters = token.uppercased().filter { $0.isLetter && $0.isASCII }
        guard !letters.isEmpty else {
            return PhoneticKey(primary: token.uppercased(), alternate: nil)
        }
        return DoubleMetaphone.encode(Array(letters))
    }

    // MARK: - Scoring

    /// What a spoken phrase and a candidate name amount to.
    public struct Match: Sendable, Hashable {
        /// 0…1, clamped. The arithmetic is fixed by the contract — see `score(spoken:against:)`.
        public let score: Double
        /// Token indices into `tokenize(spoken:)` that the name was aligned to. Empty when
        /// nothing aligned. Callers that want character offsets read `start`/`length` off
        /// those tokens.
        public let spokenTokens: Range<Int>
        public let matchedTokenCount: Int
        public let nameTokenCount: Int
        /// The phrase named this candidate's extension by one of its aliases.
        public let namedExtension: Bool
        /// The phrase named a *different* extension. A caller may reject on this alone.
        public let namedOtherExtension: Bool

        public init(
            score: Double,
            spokenTokens: Range<Int>,
            matchedTokenCount: Int,
            nameTokenCount: Int,
            namedExtension: Bool,
            namedOtherExtension: Bool
        ) {
            self.score = score
            self.spokenTokens = spokenTokens
            self.matchedTokenCount = matchedTokenCount
            self.nameTokenCount = nameTokenCount
            self.namedExtension = namedExtension
            self.namedOtherExtension = namedOtherExtension
        }

        /// Treat the name as the thing that was said.
        public var isConfident: Bool { score >= SpokenForms.confidentScore }
        /// Worth putting in front of a model, not worth priming an ASR engine with.
        public var isPlausible: Bool { score >= SpokenForms.plausibleScore }

        public static let none = Match(
            score: 0,
            spokenTokens: 0..<0,
            matchedTokenCount: 0,
            nameTokenCount: 0,
            namedExtension: false,
            namedOtherExtension: false
        )
    }

    /// Scores one spoken phrase against one candidate name.
    ///
    /// The arithmetic, fixed so two implementations can agree:
    /// 1. Tokenize both sides; drop `spokenFiller` from the spoken side, counting how many.
    /// 2. Walk the name's tokens in order. A name token first tries its own spoken
    ///    renderings — the same ones `variants` emits — against the earliest run of
    ///    unconsumed spoken tokens that reproduces one of them, which is what lets the
    ///    single token "API" consume the three tokens "a p i" and "2" consume "two"; that
    ///    match weighs 1.0. Failing that, it takes the earliest single unconsumed token
    ///    that matches phonetically (0.9) or by a shared prefix (0.8).
    /// 3. coverage = sum of those weights / nameTokenCount.
    /// 4. −0.05 unless every match landed in increasing spoken order (a subsequence, not a
    ///    bag of words); +0.08 when `namedExtension`; −0.15 when `namedOtherExtension`.
    /// 5. −0.03 for each non-filler spoken token left over beyond a slack of 2.
    /// 6. Clamp to 0…1.
    ///
    /// In-order alignment rather than best-of-all-pairings because "handler login" is not
    /// how anyone refers to loginHandler, and a bag of words scores it identically.
    ///
    /// Step 4 spells the order rule as a penalty on the wrong shape rather than a bonus on
    /// the right one, and it has to: a phrase that matches every token of the name has a
    /// coverage of exactly 1.0, so a bonus added to it is thrown away by the clamp in step 6
    /// and "handler login" comes out equal to "login handler". The 0.05 is the same 0.05
    /// either way; putting it on the losing side is what makes it survive to the caller.
    ///
    /// The extension is *not* one of `nameTokenCount`'s tokens, and that is a deliberate
    /// departure from counting every token the name has. Counting it puts the headline
    /// utterance — "the login handler file" against loginHandler.tsx — at two matches out of
    /// three, which lands on 0.72 minus a rounding error: the exact case the feature exists
    /// for, sitting on the wrong side of the confidence line because the user did not
    /// pronounce a suffix nobody pronounces. Naming the extension is rewarded by the +0.08
    /// bonus instead, and naming the wrong one is punished, so the signal is still carried.
    public static func score(spoken: String, against name: String) -> Match {
        let heard = Heard(spoken)
        guard !heard.kept.isEmpty, let prepared = PreparedName(name) else { return .none }

        var consumed = [Bool](repeating: false, count: heard.kept.count)
        return heard.remapped(
            Self.aligned(prepared, in: heard, range: heard.kept.indices, consumed: &consumed)
        )
    }

    /// One tokenized utterance, with the filler already dropped.
    ///
    /// Split out of `score` so `bestMatch` can tokenize a paragraph once instead of once per
    /// window per candidate; the phonetic keys travel with it for the same reason. See the note
    /// on `bestMatch` for the measurement that made that worth doing.
    ///
    /// Public because the caller that matters is in another module: `ScreenContext.narrowed`
    /// scores 200 names against one transcript, and without a shape to hold the tokenizing in,
    /// it paid for 200 identical passes over the same paragraph. It is *not* new contract
    /// surface — every field is derived from `tokenize`, `isFiller` and `phoneticKey`, all three
    /// already pinned by the vectors — so the C# port may build the same cache or skip it
    /// without any score moving.
    public struct Heard {
        /// Every token of the original string, so a caller's offsets survive.
        public let all: [SpokenToken]
        /// The non-filler tokens, which are the only ones the alignment sees.
        public let kept: [String]
        /// `kept[i]` is `all[keptIndices[i]]`. Without the mapping a caller highlighting the
        /// phrase would land two words to the left of it as soon as anyone said "the".
        let keptIndices: [Int]
        /// `phoneticKey(for:)` per kept token, nil below the three characters
        /// `firstApproximate` refuses to guess at. Computed once because a Double Metaphone key
        /// is the single most expensive thing in a score and it does not depend on the name.
        let keys: [PhoneticKey?]

        public init(_ spoken: String) {
            self.init(tokens: SpokenForms.tokenize(spoken: spoken))
        }

        /// The tagger already needs these exact tokens and their source offsets.
        /// Build its loose-match data only when needed, without tokenizing again.
        init(tokens all: [SpokenToken]) {
            var kept: [String] = []
            var keptIndices: [Int] = []
            var keys: [PhoneticKey?] = []
            for (index, token) in all.enumerated() where !SpokenForms.isFiller(token.text) {
                keptIndices.append(index)
                kept.append(token.text)
                keys.append(token.text.count >= 3 ? SpokenForms.phoneticKey(for: token.text) : nil)
            }
            self.all = all
            self.kept = kept
            self.keptIndices = keptIndices
            self.keys = keys
        }

        /// Turns kept-token indices back into the caller's own token space.
        func remapped(_ match: Match) -> Match {
            guard !match.spokenTokens.isEmpty else { return match }
            let lower = keptIndices[match.spokenTokens.lowerBound]
            let upper = keptIndices[match.spokenTokens.upperBound - 1] + 1
            return Match(
                score: match.score,
                spokenTokens: lower..<upper,
                matchedTokenCount: match.matchedTokenCount,
                nameTokenCount: match.nameTokenCount,
                namedExtension: match.namedExtension,
                namedOtherExtension: match.namedOtherExtension
            )
        }
    }

    /// The half of a score that depends only on the name.
    ///
    /// Every field here was recomputed inside `score` on every call, which meant `bestMatch`
    /// rebuilt one candidate's renderings and extension sequences once per window — six times
    /// the transcript's length, for each of up to 200 candidates. Pure memoization: nothing
    /// here decides anything, so no score moves, which matters because that arithmetic is the
    /// contract `shared/spoken-forms-test-vectors.json` pins and the C# port has to reproduce.
    struct PreparedName {
        let nameTokens: [String]
        /// `renderings(ofNameToken:)` per name token, already split into word sequences.
        let renderings: [[[String]]]
        /// Lowercased name token, and its phonetic key where it is long enough to have one.
        let lowered: [String]
        let keys: [PhoneticKey?]
        let ext: String?
        let extensionSequences: [[String]]

        /// Nil when the name has no tokens to align — `score` returns `.none` for that.
        init?(_ name: String) {
            let base = SpokenForms.basename(of: name)
            let ext = SpokenForms.fileExtension(of: base)
            let nameTokens = SpokenForms.tokens(of: SpokenForms.stem(of: base, extension: ext))
            guard !nameTokens.isEmpty else { return nil }
            self.nameTokens = nameTokens
            self.renderings = nameTokens.map { token in
                SpokenForms.renderings(ofNameToken: token)
                    .map { $0.split(separator: " ").map(String.init) }
            }
            let lowered = nameTokens.map { $0.lowercased() }
            self.lowered = lowered
            // Three characters is `firstApproximate`'s own floor: below it every token is
            // phonetically near every other one, so no key is ever asked for.
            self.keys = lowered.map { $0.count >= 3 ? SpokenForms.phoneticKey(for: $0) : nil }
            self.ext = ext
            self.extensionSequences = ext.map { SpokenForms.extensionSequences(for: $0) } ?? []
        }
    }

    /// The scoring arithmetic itself, over one window of kept tokens.
    ///
    /// The only implementation of the steps documented on `score(spoken:against:)`; both public
    /// entry points go through here so there is one copy of the numbers rather than a fast path
    /// that can drift from the specified one. `spokenTokens` comes back in kept-token indices —
    /// `Heard.remapped` is what puts it into the caller's space.
    static func aligned(
        _ name: PreparedName,
        in heard: Heard,
        range: Range<Int>,
        consumed: inout [Bool]
    ) -> Match {
        guard !range.isEmpty else { return .none }
        for i in range { consumed[i] = false }

        let kept = heard.kept
        var weightSum = 0.0
        var matched = 0
        var starts: [Int] = []

        for (index, sequences) in name.renderings.enumerated() {
            if let run = Self.firstRun(of: sequences, in: kept, range: range, consumed: consumed) {
                for i in run { consumed[i] = true }
                weightSum += 1.0
                matched += 1
                starts.append(run.lowerBound)
                continue
            }
            if let (found, weight) = Self.firstApproximate(
                of: name.lowered[index],
                key: name.keys[index],
                in: heard,
                range: range,
                consumed: consumed
            ) {
                consumed[found] = true
                weightSum += weight
                matched += 1
                starts.append(found)
            }
        }

        // The extension is looked for only among what the name did not already claim, so a
        // name like "swift" in Package.swift cannot be counted twice.
        var namedExtension = false
        var namedOtherExtension = false
        if name.ext != nil,
           let run = Self.firstRun(
               of: name.extensionSequences,
               in: kept,
               range: range,
               consumed: consumed
        ) {
            namedExtension = true
            for i in run { consumed[i] = true }
        } else {
            // Without a name token or this candidate's extension, the result is
            // necessarily .none. Most windows are unrelated prose: avoid searching
            // every other extension's aliases for an answer we already cannot use.
            guard matched > 0 else { return .none }
            for i in range where !consumed[i] {
                if Self.namesSomeOtherExtension(kept[i], than: name.ext) {
                    namedOtherExtension = true
                    break
                }
            }
        }

        guard matched > 0 || namedExtension else { return .none }

        var score = weightSum / Double(name.nameTokens.count)
        if matched > 0, starts != starts.sorted() { score -= 0.05 }
        if namedExtension { score += 0.08 }
        if namedOtherExtension { score -= 0.15 }

        // Every candidate visits up to six windows per transcript token. Count and
        // locate consumed words in one scan, without allocating two arrays per window.
        var leftover = 0
        var lower: Int?
        var upper: Int?
        for i in range {
            if consumed[i] {
                if lower == nil { lower = i }
                upper = i + 1
            } else {
                leftover += 1
            }
        }
        if leftover > 2 { score -= 0.03 * Double(leftover - 2) }
        score = min(1.0, max(0.0, score))

        // The span is closed over every consumed index rather than over the run starts,
        // because a run consumed more than its first token: "a p i" is one match and three
        // words, and a caller highlighting `spokenTokens` has to cover all three.
        return Match(
            score: score,
            spokenTokens: (lower ?? range.lowerBound)..<(upper ?? range.lowerBound + 1),
            matchedTokenCount: matched,
            nameTokenCount: name.nameTokens.count,
            namedExtension: namedExtension,
            namedOtherExtension: namedOtherExtension
        )
    }

    /// The best window of `transcript` that reads as a reference to `name`.
    ///
    /// Scores every contiguous run of 1…6 non-filler tokens and keeps the highest. Bounded
    /// at 6 because a spoken reference longer than that is a sentence, not a name. Ties go to
    /// the earliest window, and then to the shortest — a caller that highlights the span should
    /// not have it grow by two words that changed nothing.
    ///
    /// The window bound is *not* what makes narrowing 200 candidates affordable, which is what
    /// this comment used to claim. Six windows per token means ~6N `aligned` calls per
    /// candidate, so the cost is linear in the utterance and the constant factor is everything.
    /// With the name's renderings rebuilt and a Double Metaphone key recomputed for every word
    /// inside every window, 200 names against a 136-word transcript measured at 3.2 s of pure
    /// arithmetic optimised, which `DictationController` was paying on the main actor between
    /// transcription and injection. Hoisting that work into `Heard` and `PreparedName` — pure
    /// memoization, no score moved — took the same case to 0.13 s.
    public static func bestMatch(of name: String, in transcript: String) -> Match {
        let heard = Heard(transcript)
        return bestMatch(of: name, in: heard)
    }

    /// The same search against an already-tokenized transcript.
    ///
    /// This is the shape a caller with 200 candidates wants: `Heard` costs one pass over the
    /// utterance and is identical for every candidate, so tokenizing it per candidate was 199
    /// wasted passes. `ScreenContext.narrowed(toMentionsIn:)` is that caller.
    public static func bestMatch(of name: String, in heard: Heard) -> Match {
        guard !heard.kept.isEmpty, let prepared = PreparedName(name) else { return .none }

        // One scratch buffer for every window: `aligned` clears the range it is given, so the
        // allocation happens once per candidate rather than once per window.
        var consumed = [Bool](repeating: false, count: heard.kept.count)
        var best = Match.none
        for start in heard.kept.indices {
            for length in 1...6 where start + length <= heard.kept.count {
                let match = Self.aligned(
                    prepared,
                    in: heard,
                    range: start..<(start + length),
                    consumed: &consumed
                )
                guard match.score > best.score else { continue }
                best = heard.remapped(match)
                // Scores are clamped to one, and enumeration already follows the
                // contracted earliest/shortest tie order. No later window can win.
                if best.score == 1 { return best }
            }
        }

        return best
    }

    // MARK: - The bias budget

    /// Merges the user's dictionary phrases with harvested screen names inside one ASR
    /// context budget.
    ///
    /// Lives here rather than in `DictionaryStore` for one reason that matters: CI cannot
    /// build the app target at all, so a merge written there is a merge nobody ever tests.
    /// The rules are absolute rather than proportional — dictionary entries win ties and
    /// keep their order, because the user typed those deliberately and a harvested name is a
    /// guess made from an accessibility tree.
    ///
    /// Contract: dictionary order is never disturbed; case-insensitive duplicates are
    /// dropped from the harvested side, never from the dictionary side; harvested names are
    /// appended in the order given (which is rank order) until either `harvestedShare` or
    /// the remaining room runs out; the result is never longer than `limit`.
    public static func mergedBiasPhrases(
        dictionary: [String],
        harvested: [String],
        limit: Int = DictionaryCorrector.biasLimit,
        harvestedShare: Int = harvestedBiasShare
    ) -> [String] {
        guard limit > 0 else { return [] }

        var out: [String] = []
        var seen = Set<String>()

        for phrase in dictionary {
            let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, out.count < limit else { continue }
            // Deliberately not de-duplicated: two dictionary rows that differ only in case
            // are the user's business, and re-ordering or dropping one of them here would
            // make the bias list disagree with the list the settings window shows.
            out.append(trimmed)
            seen.insert(trimmed.lowercased())
        }

        var taken = 0
        for phrase in harvested {
            guard taken < harvestedShare, out.count < limit else { break }
            let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            out.append(trimmed)
            taken += 1
        }

        return out
    }
}
