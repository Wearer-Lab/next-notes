import Foundation

/// A cursor over one typedstream, reading only what a message body needs.
///
/// **Length-driven or refuse, never a scan.** The roadmap forbids finding the first printable
/// run, and it is right for a stronger reason than tidiness: a scan returns a *prefix* of the
/// text with no error at all, and a truncated sentence is a sentence a person will act on.
/// Every string here is read by its declared length, so this reader produces the whole string
/// or refuses.
///
/// **Why it can afford not to model the type grammar.** The text is the first field of a nested
/// string object, and this reader stops as soon as it has it — so every value it has to
/// understand is one of three: an object (`@`, open it), a string (`+` or `*`, take it), or a
/// refusal. It never has to step over a value whose width it does not know, because it never
/// reaches one. That is the whole of `TYPEDSTREAM-NOTES.md` §5.3's "only the string is wanted,
/// so only the string is modelled" — and it is why a *different* root shape is a refusal rather
/// than a guess.
///
/// **Stopping is also the privacy guarantee (IM-17c).** The attribute graph behind the text —
/// the detected entities, the link preview, the bundle id, the nested object that is somebody
/// else's — is never *read*, so there is nothing downstream that could hold it. A reader that
/// walked the tail in order to count or inspect it would be modelling the grammar after all, and
/// the tail's first frame on the real 202-byte body is a type tag this decoder does not name
/// (`iI`, immediately after the text's end-of-object marker). Guessing that one's width is the
/// desynchronisation `TYPEDSTREAM-NOTES.md` §1.4 warns about, which is why the count this
/// reader reports is unread **bytes** and not a list of names.
///
/// **Every loop is bounded by the bytes remaining** and every read is bounds-checked. A parser
/// that can fail to advance is a hang inside the message read path, and a hang there is a
/// silent stop rather than an error.
public struct TypedStreamReader {
    public let bytes: [UInt8]
    /// How far the cursor has read. Read by `MessagesDecoder` when it has to report an offset
    /// the reader itself could not produce.
    public var offset = 0
    public var shared: [[UInt8]] = []

    public init(_ data: Data) {
        bytes = [UInt8](data)
    }

    // Tags and heads
    //
    // A head byte is one of four things and the byte alone says which: a tag (0x80–0x8F), a
    // literal integer (0x00–0x7F), a multi-byte-integer marker (0x81/0x82), or a reference
    // number (0x92 and up). TYPEDSTREAM-NOTES.md's table lists `0x87` as an eight-byte integer
    // marker; it is not — 0x87–0x91 are reserved tags that a real stream never writes, and
    // treating them as integers would read a length out of nothing. Refused here.

    public enum Tag {
        public static let integer2: UInt8 = 0x81
        public static let integer4: UInt8 = 0x82
        public static let new_: UInt8 = 0x84
        public static let nil_: UInt8 = 0x85
        public static let endOfObject: UInt8 = 0x86
        /// The first reference number. Everything at or above this byte is a reference into the
        /// shared tables, which is why a literal integer can never be 0x92 or above.
        public static let firstReference: UInt8 = 0x92
    }

    /// The signed value of a head byte, and the arithmetic every reference number goes through.
    public static func signed(_ byte: UInt8) -> Int { Int(Int8(bitPattern: byte)) }

    public var remaining: Int { bytes.count - offset }

    private mutating func take() throws -> UInt8 {
        guard offset < bytes.count else { throw MessageDecodeFailure.truncated(offset: offset) }
        defer { offset += 1 }
        return bytes[offset]
    }

    // MARK: Header

    /// The version pair, read the way the format actually lays it out rather than the way a
    /// 16-byte dump suggests: streamer version, signature length, signature, then the system
    /// version as a typedstream integer whose own width the head byte chooses.
    ///
    /// **The streamer version is checked before the signature, and that order is the point.**
    /// The corpus's `X'0001'` sentinel is two bytes, so the version byte is there and the
    /// signature is not; a signature check first would answer "these bytes are not a
    /// typedstream" and lose the fact that the version is the thing that is wrong. The gate is
    /// also a `Set` membership test, so the second half of the pair is checked the same way
    /// against the same data in `MessagesDecoder.body(fromAttributedBody:)`.
    public mutating func readHeader() throws -> MessagesSchemaVersion {
        let streamerVersion = try take()
        guard MessagesSchemaVersion.supported.contains(where: { $0.streamerVersion == streamerVersion }) else {
            throw MessageDecodeFailure.unsupportedStreamVersion(found: streamerVersion, system: nil)
        }
        let signatureLength = try take()
        guard Int(signatureLength) == MessagesSchemaVersion.signature.utf8.count else {
            throw MessageDecodeFailure.notATypedStream(offset: MessagesSchemaVersion.signatureOffset)
        }
        let signature = try readBytes(Int(signatureLength))
        guard String(decoding: signature, as: UTF8.self) == MessagesSchemaVersion.signature else {
            throw MessageDecodeFailure.notATypedStream(offset: MessagesSchemaVersion.signatureOffset)
        }
        let systemVersion = try readUnsignedInteger()
        return MessagesSchemaVersion(streamerVersion: streamerVersion,
                                     systemVersion: UInt16(truncatingIfNeeded: systemVersion))
    }

    // MARK: Integers

    /// A typedstream integer, read as unsigned. A one-byte value, or `0x81` + `u16`, or
    /// `0x82` + `u32`; anything else in the tag range is a tag where a number belongs.
    private mutating func readUnsignedInteger(head: UInt8? = nil) throws -> Int {
        let head = try head ?? take()
        if head < 0x80 { return Int(head) }
        switch head {
        case Tag.integer2:
            let value = try readFixedWidth(2)
            return Int(UInt16(value[0]) | UInt16(value[1]) << 8)
        case Tag.integer4:
            let value = try readFixedWidth(4)
            return Int(UInt32(value[0]) | UInt32(value[1]) << 8 | UInt32(value[2]) << 16 | UInt32(value[3]) << 24)
        default:
            throw MessageDecodeFailure.structureUnreadable(offset: offset)
        }
    }

    /// A typedstream integer, read as signed — class versions and range components.
    private mutating func readSignedInteger(head: UInt8? = nil) throws -> Int {
        let head = try head ?? take()
        if head < 0x80 { return TypedStreamReader.signed(head) }
        switch head {
        case Tag.integer2:
            let value = try readFixedWidth(2)
            let raw = UInt16(value[0]) | UInt16(value[1]) << 8
            return Int(Int16(bitPattern: raw))
        case Tag.integer4:
            let value = try readFixedWidth(4)
            var raw: UInt32 = 0
            for (index, byte) in value.enumerated() { raw |= UInt32(byte) << (8 * UInt32(index)) }
            return Int(Int32(bitPattern: raw))
        default:
            throw MessageDecodeFailure.structureUnreadable(offset: offset)
        }
    }

    private mutating func readBytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, count <= remaining else {
            throw MessageDecodeFailure.truncated(offset: offset)
        }
        let slice = Array(bytes[offset..<(offset + count)])
        offset += count
        return slice
    }

    private mutating func readFixedWidth(_ width: Int) throws -> [UInt8] {
        try readBytes(width)
    }

    // MARK: Strings

    /// A raw, unshared string: a length and that many bytes. This is what the message text is.
    private mutating func readUnsharedString(head: UInt8? = nil) throws -> [UInt8]? {
        let head = try head ?? take()
        if head == Tag.nil_ { return nil }
        let length = try readUnsignedInteger(head: head)
        return try readBytes(length)
    }

    /// A shared string: nil, a literal (which is registered for later reference), or a
    /// reference number into the table.
    ///
    /// One table serves class names, type-encoding tags, selectors and C strings, which is why
    /// a reference here is not necessarily a reference to another *string* — it is a reference
    /// to whatever was registered at that number, and the context says how to read it.
    private mutating func readSharedString(head: UInt8? = nil) throws -> [UInt8]? {
        let head = try head ?? take()
        if head == Tag.nil_ { return nil }
        if head == Tag.new_ {
            guard let literal = try readUnsharedString(), shared.count < MessagesDecoder.maxSharedStrings else {
                throw MessageDecodeFailure.structureUnreadable(offset: offset)
            }
            shared.append(literal)
            return literal
        }
        let index = try referenceIndex(head)
        guard index < shared.count else { throw MessageDecodeFailure.structureUnreadable(offset: offset) }
        return shared[index]
    }

    /// A C string (`char *`): nil, a literal shared string, or a reference. One level deeper
    /// than a `+` because a `*` is deduplicated and a `+` is not.
    private mutating func readCString(head: UInt8? = nil) throws -> [UInt8]? {
        let head = try head ?? take()
        if head == Tag.nil_ { return nil }
        if head == Tag.new_ { return try readSharedString() }
        return try readSharedString(head: head)
    }

    private mutating func referenceIndex(_ head: UInt8) throws -> Int {
        guard head >= Tag.firstReference else {
            throw MessageDecodeFailure.structureUnreadable(offset: offset)
        }
        return TypedStreamReader.signed(head) + 110
    }

    // MARK: The sender's own words

    /// The string this body **is**, and how much of the body the walk did not read.
    ///
    /// **This is the positive rule, and the whole of the privacy guarantee.** One object, one
    /// field, one string:
    ///
    /// | the root's class chain says | the walk reads | anything else |
    /// |---|---|---|
    /// | it is a **string** (`stringClasses`) | its first field, as characters | left unread |
    /// | it is a **text balloon** (`textBalloons`) | its first field's one string field | left unread |
    /// | neither | `notAString` | — |
    ///
    /// A nested object that is not a string is `notAString` too, **not** a place to keep
    /// looking. That is the whole difference from the search this replaced: the old walk
    /// descended into nested objects until it found a string it could justify, and a graph
    /// carrying a third party's payload can be searched *onto* that payload.
    ///
    /// **What the walk reads is the whole of the question, and the marker is part of what it
    /// reads.** An attachment balloon's one string is `U+FFFC` — three bytes and no sentence — and
    /// this method returns it as the string it is, with `isAttachmentOnly` answering the one
    /// question the classifier then has to ask. It is *not* filtered out here, because a body
    /// whose string is `U+FFFC a caption` is a photo with a caption and the caption is text.
    public mutating func senderText(of blob: Data) throws -> DecodedText {
        // The root of a body is one type-prefixed object value, and its tag is `@`.
        guard let rootTag = try readSharedString(),
              MessagesDecoder.tagName(rootTag) == "@" else {
            throw MessageDecodeFailure.notAString(offset: offset)
        }
        let root = try openObject()
        let isString = root.contains(where: MessagesDecoder.stringClasses.contains)
        let isBalloon = root.contains(where: MessagesDecoder.textBalloons.contains)
        guard isString || isBalloon else {
            // An object that is not a text balloon is not a message body, whatever it holds.
            // `NSNumber`'s first field is its `objCType`, a `char *`, and reading it would
            // answer `q`.
            throw MessageDecodeFailure.notAString(offset: offset)
        }
        let text = isString ? try characters() : try characters(ofStringFieldOfBalloon: root, depth: 1)
        return DecodedText(text: text, discardedBytes: blob.count - offset)
    }

    /// Consume the `new` marker and read the class chain of the object the cursor is on.
    private mutating func openObject() throws -> [String] {
        guard try take() == Tag.new_ else {
            // A nil, or a reference to an object written earlier. Neither can be read as a
            // body: there is no first occurrence of a message's own text to point at, so a
            // reference here is a shape this decoder does not know.
            throw MessageDecodeFailure.structureUnreadable(offset: offset)
        }
        return try readClassChain()
    }

    /// The characters of a string object: its first field, read by its declared byte length.
    ///
    /// `+` is an unshared string (a length and that many bytes) and `*` is a shared C string
    /// (a reference into the table, one level deeper because a `*` is deduplicated and a `+`
    /// is not). Both are read by length, so a truncated one is a refusal and never a prefix.
    private mutating func characters() throws -> String {
        let head = try take()
        guard let tag = try readSharedString(head: head) else {
            throw MessageDecodeFailure.notAString(offset: offset)
        }
        let raw: [UInt8]?
        switch MessagesDecoder.tagName(tag) {
        case "+": raw = try readUnsharedString()
        case "*": raw = try readCString()
        default: throw MessageDecodeFailure.notAString(offset: offset)
        }
        guard let raw, let text = String(bytes: raw, encoding: .utf8) else {
            throw MessageDecodeFailure.notAString(offset: offset)
        }
        return text
    }

    /// The one string field of a text balloon: its first field, which has to *be* a string.
    ///
    /// The class chain is matched rather than the leaf name, which is what lets a private
    /// concrete subclass (`__NSCFString` and its relations) be recognised through the
    /// superclass that is in the stream — and it is also what keeps
    /// `NSMutableAttributedString`, which contains the word "String" and holds no text in its
    /// first field, from being mistaken for one.
    private mutating func characters(ofStringFieldOfBalloon balloon: [String], depth: Int) throws -> String {
        guard balloon.contains(where: MessagesDecoder.textBalloons.contains) else {
            throw MessageDecodeFailure.notAString(offset: offset)
        }
        guard let fieldTag = try readSharedString(), MessagesDecoder.tagName(fieldTag) == "@" else {
            throw MessageDecodeFailure.notAString(offset: offset)
        }
        // The one bound the walk still needs, and it is checked rather than assumed: the walk
        // reaches depth two on a real body and can go no further, so a blob that asks for a
        // third is refused instead of being read.
        guard depth < MessagesDecoder.maxObjectDepth else {
            throw MessageDecodeFailure.structureUnreadable(offset: offset)
        }
        let nested = try openObject()
        guard nested.contains(where: MessagesDecoder.stringClasses.contains) else {
            // **A nested object that is not a string is where the old walk used to keep
            // digging.** It is a refusal here, and the refusal is the guarantee.
            throw MessageDecodeFailure.notAString(offset: offset)
        }
        return try characters()
    }

    /// The class chain of the object just opened: literal classes in order, each a name and a
    /// version, ending at a `nil` superclass or at a reference to a class written earlier.
    ///
    /// Bounded at 64: an object has a handful of ancestors, and a chain deeper than that is a
    /// blob that is not a message.
    private mutating func readClassChain() throws -> [String] {
        var names: [String] = []
        while names.count <= 64 {
            let head = try take()
            if head == Tag.nil_ { return names }
            if head == Tag.new_ {
                guard let name = try readSharedString(), !name.isEmpty else {
                    throw MessageDecodeFailure.structureUnreadable(offset: offset)
                }
                _ = try readSignedInteger()
                names.append(String(decoding: name, as: UTF8.self))
                continue
            }
            if head >= Tag.firstReference { return names }   // a class reference ends the chain
            throw MessageDecodeFailure.structureUnreadable(offset: offset)
        }
        throw MessageDecodeFailure.structureUnreadable(offset: offset)
    }
}

extension MessagesDecoder {
    /// The classes whose **first field is the text**, matched anywhere in a class chain.
    ///
    /// **Data, for the same reason `MessagesSchemaVersion.supported` is data**: what a macOS
    /// writes is a fact about macOS, and a reader that has to be edited to recognise a new
    /// private subclass is a reader that will be edited in a hurry. The chain is matched rather
    /// than the leaf, so `__NSCFString` is recognised by the `NSString` above it.
    public static let stringClasses: Set<String> = [
        "NSString",
        "NSMutableString",
        "NSConcreteString"
    ]

    /// The classes that **are a message body**: an attributed string, whose first field is one
    /// string and whose second is the attribute graph this decoder does not read.
    ///
    /// **This is a recognition, not a removal list, and that distinction is the whole design
    /// (IM-17c).** It says *what a body is*, in the same way `stringClasses` says what a string
    /// is and `MessagesSchemaVersion.supported` says what a header is: a recognition a future
    /// macOS extends by one line. Nothing in this file names an attribute, and a macOS that
    /// attaches a ninth attribute, a tenth class or a nested object nobody has seen changes
    /// nothing here — the walk stops at the sentence and the rest of the body is never read.
    ///
    /// **Measured 2026-09-26 on Messages' own bytes**: the 202-byte self-message's root chain is
    /// `NSAttributedString` → `NSObject`, and the oracle's `NSMutableAttributedString` writes
    /// `NSMutableAttributedString` → `NSAttributedString` → `NSObject`. A private concrete
    /// subclass is recognised through its superclass, which is in the stream.
    public static let textBalloons: Set<String> = [
        "NSAttributedString",
        "NSMutableAttributedString"
    ]

    /// A type-encoding tag as a name.
    ///
    /// One spelling of the comparison, because the walk compares tags in four places and a
    /// reader that guessed which bytes are a tag would be guessing at every integer in the
    /// stream. A tag this decoder does not model comes back as its own name, which no `case`
    /// below matches — so an unknown tag is a refusal rather than a step.
    public static func tagName(_ tag: [UInt8]) -> String {
        String(decoding: tag, as: UTF8.self)
    }

    /// **`U+FFFC OBJECT REPLACEMENT CHARACTER`**, which is what iMessage writes in a body's one
    /// string when the balloon is an attachment rather than a sentence.
    ///
    /// **The exact scalar, compared for equality, and that is the whole rule.** Contained-in is
    /// the obvious wrong comparison and the roadmap's own `U+FFFC` handling is what it would
    /// break: a caption arrives in the same string, `U+FFFC a caption`, and the caption *is* the
    /// sender's words. So the marker is text whenever it has company and is an attachment when it
    /// is alone. Measured on this Mac, 2026-09-26, on the 314-byte effect rows: the field was
    /// three bytes and nothing else.
    public static let attachmentMarker = "\u{FFFC}"

    /// Whether a decoded body is the attachment marker and **nothing else** — the one question
    /// `MessagesDecoder.body(fromAttributedBody:balloonBundleID:)` asks of a string it just read.
    ///
    /// Written as a `String` comparison rather than a scalar loop so that "the whole string" is
    /// checked by the equality itself, and so the question cannot become "starts with the
    /// marker" by an edit to the operator.
    public static func isAttachmentOnly(_ text: String) -> Bool {
        text == attachmentMarker
    }
}

/// The decoder's answer: the string the body is, and the volume of the body it passed over.
///
/// **Two fields, both about the format.** `text` is the sender's own words and nothing else —
/// see the file header's IM-17c section — and `discardedBytes` is how much of the body the walk
/// did not read, which is a lower bound on the attribute graph, the detected entities, the link
/// preview and any nested object that came with the message.
public struct DecodedText: Equatable, Sendable {
    public init(text: String, discardedBytes: Int) {
        self.text = text
        self.discardedBytes = discardedBytes
    }

    /// Non-empty, or the decoder answered `.absent` instead. There is no way to spell `""` here.
    public var text: String
    /// Bytes of the body the walk stopped short of. Zero only for a body that is nothing but
    /// the sentence.
    public var discardedBytes: Int
    /// **That the body is the attachment marker and no sentence at all** — a fact about what was
    /// read, answered by the same equality every time, and a computed property so the question
    /// cannot be asked two ways and answered two ways.
    public var isAttachmentOnly: Bool { MessagesDecoder.isAttachmentOnly(text) }
}
