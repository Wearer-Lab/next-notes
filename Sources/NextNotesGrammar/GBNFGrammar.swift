import Foundation

/// A llama.cpp GBNF grammar: what constrained decoding is allowed to emit.
///
/// Constrained decoding turns "usually parseable" into "parses or the generation failed".
/// The framework has had it for a long time (`llama_sampler_init_grammar`); this is the Swift
/// side, exposed once and meant to be used three times — `notes.json` extraction (Part 4,
/// Phase C), the memory review and schedule creation, where a 4B model otherwise emits JSON
/// that is almost right.
///
/// Grammars are built from a `GBNFSchema` rather than written by hand, so the shape a caller
/// decodes and the shape the sampler enforces cannot drift, and every string and array has a
/// bound: an unbounded `char*` is how a small model writes one field until the token budget
/// runs out.
public struct GBNFGrammar: Sendable, Equatable {
    /// The production rules, one per line.
    public let text: String
    /// The start symbol.
    public let root: String

    public init(text: String, root: String = "root") {
        self.text = text
        self.root = root
    }

    /// The grammar that accepts exactly the JSON `schema` describes, with bounded whitespace.
    public static func json(_ schema: GBNFSchema) -> GBNFGrammar {
        var builder = GBNFBuilder()
        let value = builder.rule(for: schema, name: "value")
        builder.add("root", "ws \(value) ws")
        return GBNFGrammar(text: builder.render())
    }

    /// A grammar whose root the caller composes, for the one shape `GBNFSchema` does not
    /// describe: a tool call's `<tool_call>` tags around a JSON body.
    ///
    /// The body is still a `GBNFSchema`, so the shape the sampler enforces and the shape the
    /// caller decodes cannot drift — what is composed here is only the wrapper, and
    /// `structuralProblems()` still checks the whole thing exactly as `json(_:)` does.
    ///
    /// The build closure *returns* the root because a schema's rule name is not always the
    /// label it was asked for: `.freeText(maxCharacters:)` defines `<name>-free`, so a root
    /// written before the rules exist would be a reference to nothing. `structuralProblems()`
    /// is what catches that, and it is why this is an internal seam rather than a string.
    public static func composed(_ build: (inout GBNFBuilder) -> String) -> GBNFGrammar {
        var builder = GBNFBuilder()
        let root = build(&builder)
        builder.add("root", root)
        return GBNFGrammar(text: builder.render())
    }

    /// Rule names referenced but never defined, and a missing start symbol. Empty for a
    /// grammar `llama_sampler_init_grammar` can parse — the same check the native parser
    /// makes, run without a vocabulary so a self-test needs no model.
    public func structuralProblems() -> [String] {
        do {
            let parsed = try GBNFParser.parse(text)
            var problems: [String] = []
            if parsed.rules[root] == nil { problems.append("no rule named \(root)") }
            for name in parsed.references.sorted() where parsed.rules[name] == nil {
                problems.append("\(name) is used but never defined")
            }
            return problems
        } catch {
            return ["unparseable: \(error)"]
        }
    }

    /// Whether `output` is a complete sentence of this grammar. Used by the self-tests to
    /// prove a scripted model's output is what the sampler would have allowed, and by the
    /// extractor to flag a provider that cannot enforce grammars.
    public func matches(_ output: String) -> Bool {
        guard let parsed = try? GBNFParser.parse(text) else { return false }
        var matcher = GBNFMatcher(rules: parsed.rules, input: Array(output.unicodeScalars))
        return matcher.ends(of: .ref(root), at: 0).contains(matcher.input.count)
    }
}

/// The JSON shapes a grammar can be built from. Every object's keys are required and in
/// order; optional values are `.nullable`.
///
/// Two cases are not JSON. `.oneOf` is the alternative the Agent planner needs — one rule per
/// selected tool, so the sampler cannot name a tool the manifest did not offer — and
/// `.freeText` is a plain answer, which is the other half of a planner round. Both are
/// bounded like everything else here: an unbounded rule is how a small model spends its
/// whole budget on one field.
public indirect enum GBNFSchema: Sendable, Equatable {
    case string(maxLength: Int)
    case integer
    case boolean
    /// `"YYYY-MM-DD"`.
    case date
    case enumeration([String])
    case nullable(GBNFSchema)
    case array(GBNFSchema, maxItems: Int)
    case object([(String, GBNFSchema)])
    /// One of several shapes, rendered `( a | b | … )` with a rule per branch.
    case oneOf([GBNFSchema])
    /// Answer text: a first character that cannot begin a call, then up to
    /// `maxCharacters - 1` of anything but a NUL.
    case freeText(maxCharacters: Int)

    public static func == (lhs: GBNFSchema, rhs: GBNFSchema) -> Bool {
        switch (lhs, rhs) {
        case (.string(let a), .string(let b)): a == b
        case (.integer, .integer), (.boolean, .boolean), (.date, .date): true
        case (.enumeration(let a), .enumeration(let b)): a == b
        case (.nullable(let a), .nullable(let b)): a == b
        case (.array(let a, let m), .array(let b, let n)): a == b && m == n
        case (.object(let a), .object(let b)):
            a.count == b.count && zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case (.oneOf(let a), .oneOf(let b)):
            a.count == b.count && zip(a, b).allSatisfy { $0 == $1 }
        case (.freeText(let a), .freeText(let b)): a == b
        default: false
        }
    }
}

/// Emits rules for a schema. Rule names are `[a-z0-9-]` only — GBNF does not allow `_`.
public struct GBNFBuilder {
    public init() {}
    private var rules: [(String, String)] = []
    private var names: Set<String> = []

    public mutating func add(_ name: String, _ body: String) {
        guard names.insert(name).inserted else { return }
        rules.append((name, body))
    }

    public func render() -> String {
        // The root first, then the shared terminals, then everything else in creation order.
        let ordered = rules.filter { $0.0 == "root" } + rules.filter { $0.0 != "root" }
        return ordered.map { "\($0.0) ::= \($0.1)" }.joined(separator: "\n") + "\n"
    }

    public func sanitized(_ name: String) -> String {
        Self.ruleName(name)
    }

    /// A GBNF rule name for any label: lowercase ASCII alphanumerics and `-`, everything else
    /// a dash. `schedule.create` becomes `schedule-create`, which is why a caller never spells
    /// a rule name itself.
    public static func ruleName(_ name: String) -> String {
        let mapped = name.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII ? Character(scalar) : "-"
        }
        return String(mapped)
    }

    /// The expression for `schema`, defining whatever rules it needs.
    public mutating func rule(for schema: GBNFSchema, name: String) -> String {
        addTerminals()
        switch schema {
        case .string(let maxLength):
            let rule = "str\(max(1, maxLength))"
            let content = Self.finiteRepetition("char", maximum: max(1, maxLength))
            add(rule, "\"\\\"\" \(content) \"\\\"\"")
            return rule
        case .integer:
            return "int"
        case .boolean:
            return "bool"
        case .date:
            return "date"
        case .enumeration(let values):
            return "(" + values.map { Self.literal("\"\($0)\"") }.joined(separator: " | ") + ")"
        case .nullable(let inner):
            return "(\(rule(for: inner, name: name)) | \"null\")"
        case .array(let item, let maxItems):
            let itemRule = rule(for: item, name: name + "-item")
            let rule = sanitized(name)
            let more = maxItems > 1 ? " (ws \",\" ws \(itemRule)){0,\(maxItems - 1)}" : ""
            add(rule, "\"[\" ws (\(itemRule)\(more))? ws \"]\"")
            return rule
        case .object(let fields):
            var parts: [String] = []
            for (index, field) in fields.enumerated() {
                let value = rule(for: field.1, name: name + "-" + field.0)
                parts.append((index > 0 ? "\",\" ws " : "") + Self.literal("\"\(field.0)\"") + " ws \":\" ws \(value)")
            }
            let rule = sanitized(name)
            add(rule, "\"{\" ws " + parts.joined(separator: " ws ") + " ws \"}\"")
            return rule
        case .oneOf(let options):
            // One rule per branch rather than a nested alternation: twelve tools make an
            // alternation a decoder has to walk, and a named branch is a name the tests and
            // the log can point at. Empty is a grammar that accepts nothing, never a rule
            // that silently matches everything.
            var branches: [String] = []
            for (index, option) in options.enumerated() {
                let branch = sanitized(name + "-opt" + String(index))
                add(branch, rule(for: option, name: name + "-opt" + String(index)))
                branches.append(branch)
            }
            guard !branches.isEmpty else {
                add("no-choice", "\"\"")
                return "no-choice"
            }
            return "(" + branches.joined(separator: " | ") + ")"
        case .freeText(let maxCharacters):
            // The first character is what makes this an answer rather than a call: `<`, `{`
            // and `[` open markup, and leading whitespace is a model's way of stalling.
            // Everything after it is bounded but otherwise free, so prose is not narrowed to
            // the JSON the rest of this file describes.
            let limit = max(1, maxCharacters)
            let rule = sanitized(name) + "-free"
            let tail = Self.finiteRepetition("[^\\x00]", maximum: limit - 1)
            add(rule, "[^<{\\[\\x00-\\x20] \(tail)")
            return rule
        }
    }

    /// b10621 rejects repetitions at 2,000 and makes larger maxima unbounded.
    /// A longer branch consumes an exact prefix before its bounded tail. Adjacent
    /// optional ranges would create many equivalent splits for the same content.
    private static func finiteRepetition(_ atom: String, maximum: Int) -> String {
        let chunk = 1_999
        var remaining = maximum
        while remaining > chunk { remaining -= chunk }
        var bounded = "\(atom){0,\(remaining)}"
        while remaining < maximum {
            bounded = "(\(atom){0,\(chunk)} | \(atom){\(chunk)} \(bounded))"
            remaining += chunk
        }
        return bounded
    }

    private mutating func addTerminals() {
        guard !names.contains("ws") else { return }
        // Bounded, so the model cannot spend its budget on newlines between two keys.
        add("ws", "[ \\t\\n]{0,8}")
        add("char", "[^\"\\\\\\x00-\\x1F] | \"\\\\\" [\"\\\\/bfnrt]")
        add("int", "\"0\" | [1-9] [0-9]{0,6}")
        add("bool", "\"true\" | \"false\"")
        add("date", "\"\\\"\" [0-9]{4} \"-\" [0-1] [0-9] \"-\" [0-3] [0-9] \"\\\"\"")
    }

    /// A GBNF string literal.
    public static func literal(_ raw: String) -> String {
        "\"" + raw.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

// MARK: - Parsing and matching

/// The subset of GBNF this app emits, parsed well enough to check references and to match a
/// string: literals, character classes with ranges, negation and `\x`/`\u` escapes, rule
/// references, groups, alternation, `.`, and the `* + ? {m} {m,} {m,n}` repetitions.
public indirect enum GBNFNode: Sendable {
    case literal([Unicode.Scalar])
    case charClass(negated: Bool, ranges: [ClosedRange<UInt32>])
    case any
    case ref(String)
    case sequence([GBNFNode])
    case alternation([GBNFNode])
    case repetition(GBNFNode, min: Int, max: Int?)
}

public enum GBNFParser {
    public struct Parsed {
        public init(rules: [String: GBNFNode] = [:], references: Set<String> = []) { self.rules = rules; self.references = references }
        public var rules: [String: GBNFNode] = [:]
        public var references: Set<String> = []
    }

    public struct Failure: Error, CustomStringConvertible {
        public init(description: String) { self.description = description }
        public let description: String
    }

    public static func parse(_ text: String) throws -> Parsed {
        var cursor = Cursor(scalars: Array(text.unicodeScalars))
        var parsed = Parsed()
        while true {
            cursor.skipSpace(newlines: true)
            guard !cursor.atEnd else { break }
            let name = cursor.name()
            guard !name.isEmpty else { throw Failure(description: "expected a rule name at \(cursor.index)") }
            cursor.skipSpace(newlines: false)
            guard cursor.consume("::=") else { throw Failure(description: "expected ::= after \(name)") }
            let body = try alternation(&cursor, depth: 0, references: &parsed.references)
            parsed.rules[name] = body
        }
        return parsed
    }

    private static func alternation(_ cursor: inout Cursor, depth: Int, references: inout Set<String>) throws -> GBNFNode {
        var options = [try sequence(&cursor, depth: depth, references: &references)]
        while true {
            cursor.skipSpace(newlines: depth > 0)
            guard cursor.peek == "|" else { break }
            cursor.index += 1
            options.append(try sequence(&cursor, depth: depth, references: &references))
        }
        return options.count == 1 ? options[0] : .alternation(options)
    }

    private static func sequence(_ cursor: inout Cursor, depth: Int, references: inout Set<String>) throws -> GBNFNode {
        var items: [GBNFNode] = []
        while true {
            cursor.skipSpace(newlines: depth > 0)
            guard let scalar = cursor.peek else { break }
            var item: GBNFNode
            switch scalar {
            case "\"":
                item = .literal(try literal(&cursor))
            case "[":
                item = try charClass(&cursor)
            case "(":
                cursor.index += 1
                item = try alternation(&cursor, depth: depth + 1, references: &references)
                cursor.skipSpace(newlines: true)
                guard cursor.peek == ")" else { throw Failure(description: "unclosed group") }
                cursor.index += 1
            case ".":
                cursor.index += 1
                item = .any
            case "|", ")", "\n":
                return items.count == 1 ? items[0] : .sequence(items)
            default:
                // A rule reference — unless it is the next rule's name, `name ::=`.
                let start = cursor.index
                let name = cursor.name()
                guard !name.isEmpty else { throw Failure(description: "unexpected \(scalar) at \(start)") }
                var lookahead = cursor
                lookahead.skipSpace(newlines: false)
                if lookahead.consume("::=") {
                    cursor.index = start
                    return items.count == 1 ? items[0] : .sequence(items)
                }
                references.insert(name)
                item = .ref(name)
            }
            item = try postfix(&cursor, item)
            items.append(item)
        }
        return items.count == 1 ? items[0] : .sequence(items)
    }

    private static func postfix(_ cursor: inout Cursor, _ item: GBNFNode) throws -> GBNFNode {
        switch cursor.peek {
        case "*": cursor.index += 1; return .repetition(item, min: 0, max: nil)
        case "+": cursor.index += 1; return .repetition(item, min: 1, max: nil)
        case "?": cursor.index += 1; return .repetition(item, min: 0, max: 1)
        case "{":
            cursor.index += 1
            let low = cursor.number() ?? 0
            var high: Int? = low
            if cursor.peek == "," {
                cursor.index += 1
                high = cursor.number()
            }
            guard cursor.peek == "}" else { throw Failure(description: "unclosed repetition") }
            cursor.index += 1
            return .repetition(item, min: low, max: high)
        default:
            return item
        }
    }

    private static func literal(_ cursor: inout Cursor) throws -> [Unicode.Scalar] {
        cursor.index += 1
        var result: [Unicode.Scalar] = []
        while let scalar = cursor.peek, scalar != "\"" {
            result.append(try escaped(&cursor))
        }
        guard cursor.peek == "\"" else { throw Failure(description: "unclosed literal") }
        cursor.index += 1
        return result
    }

    private static func charClass(_ cursor: inout Cursor) throws -> GBNFNode {
        cursor.index += 1
        var negated = false
        if cursor.peek == "^" {
            negated = true
            cursor.index += 1
        }
        var ranges: [ClosedRange<UInt32>] = []
        while let scalar = cursor.peek, scalar != "]" {
            let low = try escaped(&cursor).value
            if cursor.peek == "-", cursor.peek(offset: 1) != "]" {
                cursor.index += 1
                let high = try escaped(&cursor).value
                ranges.append(low...max(low, high))
            } else {
                ranges.append(low...low)
            }
        }
        guard cursor.peek == "]" else { throw Failure(description: "unclosed character class") }
        cursor.index += 1
        return .charClass(negated: negated, ranges: ranges)
    }

    private static func escaped(_ cursor: inout Cursor) throws -> Unicode.Scalar {
        guard let scalar = cursor.peek else { throw Failure(description: "unexpected end") }
        cursor.index += 1
        guard scalar == "\\" else { return scalar }
        guard let next = cursor.peek else { throw Failure(description: "dangling escape") }
        cursor.index += 1
        switch next {
        case "n": return "\n"
        case "t": return "\t"
        case "r": return "\r"
        case "x", "u", "U":
            let digits = next == "x" ? 2 : (next == "u" ? 4 : 8)
            var value: UInt32 = 0
            for _ in 0..<digits {
                guard let digit = cursor.peek, let hex = UInt32(String(digit), radix: 16) else {
                    throw Failure(description: "bad hex escape")
                }
                value = value * 16 + hex
                cursor.index += 1
            }
            guard let result = Unicode.Scalar(value) else { throw Failure(description: "bad scalar") }
            return result
        default:
            return next
        }
    }

    public struct Cursor {
        public init(scalars: [Unicode.Scalar], index: Int = 0) { self.scalars = scalars; self.index = index }
        public let scalars: [Unicode.Scalar]
        public var index = 0

        public var atEnd: Bool { index >= scalars.count }
        public var peek: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }
        public func peek(offset: Int) -> Unicode.Scalar? {
            index + offset < scalars.count ? scalars[index + offset] : nil
        }

        public mutating func skipSpace(newlines: Bool) {
            while let scalar = peek {
                if scalar == "#" {
                    while let next = peek, next != "\n" { index += 1 }
                } else if scalar == " " || scalar == "\t" || scalar == "\r" || (newlines && scalar == "\n") {
                    index += 1
                } else {
                    break
                }
            }
        }

        public mutating func consume(_ text: String) -> Bool {
            let target = Array(text.unicodeScalars)
            guard index + target.count <= scalars.count, Array(scalars[index..<index + target.count]) == target
            else { return false }
            index += target.count
            return true
        }

        public mutating func name() -> String {
            var result = ""
            while let scalar = peek, scalar.isASCII,
                  CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" {
                result.unicodeScalars.append(scalar)
                index += 1
            }
            return result
        }

        public mutating func number() -> Int? {
            var result = ""
            while let scalar = peek, ("0"..."9").contains(scalar) {
                result.unicodeScalars.append(scalar)
                index += 1
            }
            return Int(result)
        }
    }
}

/// Every position a node can end at, from a start position. Rule references are memoised,
/// so the bounded repetitions this app emits stay linear in the input.
public struct GBNFMatcher {
    public let rules: [String: GBNFNode]
    public let input: [Unicode.Scalar]
    private var memo: [String: [Int: Set<Int>]] = [:]

    public init(rules: [String: GBNFNode], input: [Unicode.Scalar]) {
        self.rules = rules
        self.input = input
    }

    public mutating func ends(of node: GBNFNode, at position: Int) -> Set<Int> {
        switch node {
        case .literal(let scalars):
            guard position + scalars.count <= input.count,
                  Array(input[position..<position + scalars.count]) == scalars else { return [] }
            return [position + scalars.count]
        case .charClass(let negated, let ranges):
            guard position < input.count else { return [] }
            let value = input[position].value
            let inClass = ranges.contains { $0.contains(value) }
            return inClass != negated ? [position + 1] : []
        case .any:
            return position < input.count ? [position + 1] : []
        case .ref(let name):
            if let cached = memo[name]?[position] { return cached }
            guard let rule = rules[name] else { return [] }
            // Seeded empty: a left-recursive reference matches nothing rather than looping.
            memo[name, default: [:]][position] = []
            let result = ends(of: rule, at: position)
            memo[name, default: [:]][position] = result
            return result
        case .sequence(let items):
            var frontier: Set<Int> = [position]
            for item in items {
                var next: Set<Int> = []
                for start in frontier { next.formUnion(ends(of: item, at: start)) }
                frontier = next
                if frontier.isEmpty { break }
            }
            return frontier
        case .alternation(let options):
            var result: Set<Int> = []
            for option in options { result.formUnion(ends(of: option, at: position)) }
            return result
        case .repetition(let item, let low, let high):
            var result: Set<Int> = low == 0 ? [position] : []
            var visited: Set<Int> = result
            var frontier: Set<Int> = [position]
            var count = 0
            while !frontier.isEmpty, high.map({ count < $0 }) ?? true {
                var next: Set<Int> = []
                for start in frontier { next.formUnion(ends(of: item, at: start)) }
                count += 1
                if count >= low {
                    next.subtract(visited)
                    visited.formUnion(next)
                    result.formUnion(next)
                }
                frontier = next
            }
            return result
        }
    }
}
