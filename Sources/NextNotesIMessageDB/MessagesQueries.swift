import Foundation
import SQLite3

/// One row of `message`, as far as this database lets us read it.
///
/// A `nil` in an optional field means "this database has no such column", not "this
/// message's value was absent" — the two read the same way on purpose, because the only
/// question a caller can act on is whether the *database* can answer at all, and that is
/// `MessagesCapabilities`. **One field is the exception and says so on itself:
/// `isAudioMessage`**, because for that one the two answers are different claims rather than
/// the same claim in two words.
public struct MessageRow: Equatable, Sendable {
    public init(
        rowID: Int64 = 0,
        guid: String = "",
        text: String? = nil,
        isFromMe: Bool = false,
        service: String? = nil,
        handleID: Int64? = nil,
        date: Int64? = nil,
        attributedBody: Data? = nil,
        payloadData: Data? = nil,
        balloonBundleID: String? = nil,
        isSent: Bool? = nil,
        isRetracted: Bool? = nil,
        dateEdited: Int64? = nil,
        associatedMessageGUID: String? = nil,
        threadOriginatorGUID: String? = nil,
        threadOriginatorPart: String? = nil,
        isDelivered: Bool? = nil,
        cacheHasAttachments: Bool? = nil,
        isAudioMessage: Bool? = nil
    ) {
        self.rowID = rowID
        self.guid = guid
        self.text = text
        self.isFromMe = isFromMe
        self.service = service
        self.handleID = handleID
        self.date = date
        self.attributedBody = attributedBody
        self.payloadData = payloadData
        self.balloonBundleID = balloonBundleID
        self.isSent = isSent
        self.isRetracted = isRetracted
        self.dateEdited = dateEdited
        self.associatedMessageGUID = associatedMessageGUID
        self.threadOriginatorGUID = threadOriginatorGUID
        self.threadOriginatorPart = threadOriginatorPart
        self.isDelivered = isDelivered
        self.cacheHasAttachments = cacheHasAttachments
        self.isAudioMessage = isAudioMessage
    }

    /// `message.ROWID` — the watermark IM-06 advances, and an opaque handle here.
    public var rowID: Int64 = 0
    /// `message.guid`.
    public var guid: String = ""
    /// `message.text`. Routinely NULL for an iMessage; IM-05 decodes the body instead,
    /// which is why a `nil` here is a normal row and not a failure.
    public var text: String?
    /// `message.is_from_me`. **A column, not a direction** — IM-08 turns it into one, and
    /// which way it runs is IM-01's answer, not this task's.
    public var isFromMe: Bool = false
    /// `message.service`.
    public var service: String?
    /// `message.handle_id`: a `handle.ROWID` and nothing more.
    public var handleID: Int64?
    /// `message.date`, nanoseconds since 2001-01-01 — Apple's epoch, not Unix.
    public var date: Int64?
    /// `message.attributedBody`, the typedstream.
    public var attributedBody: Data?
    /// `message.payload_data`.
    public var payloadData: Data?
    /// `message.balloon_bundle_id` — the extension a non-text balloon came from.
    public var balloonBundleID: String?
    /// `message.is_sent`.
    public var isSent: Bool?
    /// `message.is_retracted`.
    public var isRetracted: Bool?
    /// `message.date_edited`.
    public var dateEdited: Int64?
    /// `message.associated_message_guid` — a reaction's, an edit's or a retraction's target.
    public var associatedMessageGUID: String?
    /// `message.thread_originator_guid` — the row this one answers.
    public var threadOriginatorGUID: String?
    /// `message.thread_originator_part`.
    public var threadOriginatorPart: String?
    /// `message.is_delivered`.
    public var isDelivered: Bool?
    /// `message.cache_has_attachments`.
    public var cacheHasAttachments: Bool?
    /// `message.is_audio_message` — a voice note.
    ///
    /// **The one optional field whose absence changes what a row *is* rather than what it
    /// says**, which is why it is a capability and not a plain probed column. Every other `nil`
    /// here means "this database cannot answer that about this row"; a `nil` here means the
    /// database cannot tell a voice note from a body this Mac failed to read, so the decoder
    /// has to say the second rather than the first. See `MessagesCapabilities.hasAudioMessage`.
    public var isAudioMessage: Bool?
}

/// One row of `chat`, with the participants the join tables can name.
public struct ChatRow: Equatable, Sendable {
    public init(
        rowID: Int64 = 0,
        guid: String = "",
        chatIdentifier: String? = nil,
        displayName: String? = nil,
        serviceName: String? = nil,
        participants: [String] = []
    ) {
        self.rowID = rowID
        self.guid = guid
        self.chatIdentifier = chatIdentifier
        self.displayName = displayName
        self.serviceName = serviceName
        self.participants = participants
    }

    public var rowID: Int64 = 0
    /// `chat.guid`. The paired chat is identified by this and nothing else.
    public var guid: String = ""
    /// `chat.chat_identifier`.
    public var chatIdentifier: String?
    /// `chat.display_name`.
    public var displayName: String?
    /// `chat.service_name`.
    public var serviceName: String?
    /// `handle.uncanonicalized_id` for every handle joined to this chat, sorted.
    public var participants: [String] = []
}

/// One row of `attachment`, as far as the join table can name it.
///
/// **No file is opened and no path is resolved.** IM-14 copies attachments out and owns
/// everything about doing that safely; this type is the *row*, and a filename in it is the
/// name Messages wrote rather than something this app has decided to trust.
///
/// **Lived in `AttachmentJoinResolver.swift` until 2026-09-26**, whose copy of it was the second
/// place a Messages column name existed — every field below is one, named in its own comment.
/// It is here now because the type, its columns, the statement that reads it and the reader that
/// fills it are one fact, and this file is where that fact lives.
public struct MessagesAttachment: Equatable, Sendable {
    public init(
        guid: String = "",
        filename: String? = nil,
        uti: String? = nil,
        mimeType: String? = nil,
        transferState: Int64? = nil,
        totalBytes: Int64? = nil
    ) {
        self.guid = guid
        self.filename = filename
        self.uti = uti
        self.mimeType = mimeType
        self.transferState = transferState
        self.totalBytes = totalBytes
    }

    /// `attachment.guid`.
    public var guid: String = ""
    /// `attachment.filename`.
    public var filename: String?
    /// `attachment.uti` — `public.jpeg` and friends. The authoritative type on Apple
    /// platforms, and `mimeType` is the one a person reads.
    public var uti: String?
    /// `attachment.mime_type`.
    public var mimeType: String?
    /// `attachment.transfer_state`. A row still transferring is why the settling race
    /// exists at all, so this is carried rather than filtered on: a caller that wants
    /// "downloaded only" says so rather than having the value hidden from it.
    public var transferState: Int64?
    /// `attachment.total_bytes`.
    public var totalBytes: Int64?
}

/// Every statement this task runs against a Messages database, and every raw column name
/// in it.
///
/// **This file is the only place a Messages column name is written down.** A statement is
/// built by asking the probed `MessagesSchema` what this database has, and a column that
/// is not there is projected as `NULL AS <name>` — so the value reads nil and the row is
/// still a row. Nothing outside this file can name a column, which is what keeps
/// "the capability struct drives every query" a fact rather than a habit.
///
/// **That sentence was a claim with one exception until 2026-09-26**, when
/// `AttachmentJoinResolver` carried its own `message_attachment_join` and `attachment`
/// column names, its own `PRAGMA` probe and its own column readers, and said in a comment
/// that the exception was a debt. It is not an exception any more: both tables are in
/// `MessagesSchemaProbe.probedTables`, the statement is `attachments(schema:)`, the presence
/// rule is `canReadAttachments(_:)`, and the reader is `attachmentRow(_:)`. A second place
/// for a name is the kind of thing nothing fails about, which is exactly why it has to be
/// deleted rather than documented.
///
/// Raw SQLite rows stop here. What reaches the agent layer is IM-05's `IMessageEnvelope`.
public enum MessagesQueries {
    /// One projected column: which table it is in, what SQLite calls it, what the row
    /// field is called, and the rule for whether this database has it.
    public struct Column: Sendable {
        public enum Table: String, Sendable {
            case message = "m"
            case chat = "c"
            case handle = "h"
            /// The join table from `message` to `attachment`. Read by `attachments(schema:)` and
            /// named here rather than in the resolver, for the reason in this file's header.
            case messageAttachmentJoin = "j"
            case attachment = "a"

            /// The schema key this table is probed under.
            public var name: String {
                switch self {
                case .message: "message"
                case .chat: "chat"
                case .handle: "handle"
                case .messageAttachmentJoin: "message_attachment_join"
                case .attachment: "attachment"
                }
            }
        }

        /// Why this column is projected, which is also how a query asks whether it can be.
        public enum Presence: Sendable {
            /// Without this one it is not a Messages database, and the open says so.
            case identity
            /// Present when the capability it stands for is on.
            case capability(MessagesCapability)
            /// Present when the table has the column. `cache_has_attachments`,
            /// `thread_originator_part` and `handle.uncanonicalized_id` are probed but are not
            /// one of the ten — and the reason `is_audio_message` *is* one of the ten is
            /// `MessagesCapabilities.hasAudioMessage`'s own comment.
            case column
        }

        public let table: Table
        public let raw: String
        public let alias: String
        public let presence: Presence

        public init(_ table: Table, _ raw: String, _ alias: String, _ presence: Presence) {
            self.table = table
            self.raw = raw
            self.alias = alias
            self.presence = presence
        }

        public func isPresent(in schema: MessagesSchema) -> Bool {
            switch presence {
            case .identity: schema.has(table.name, raw)
            case .capability(let capability): schema.capabilities.flag(for: capability)
            case .column: schema.has(table.name, raw)
            }
        }
    }

    // MARK: - The columns

    /// `message`, in projection order. The ten optional ones are named through
    /// `MessagesCapability` so the name and the flag that governs it cannot disagree.
    public static let messageColumns: [Column] = [
        Column(.message, "ROWID", "rowID", .identity),
        Column(.message, "guid", "guid", .identity),
        Column(.message, "text", "text", .column),
        Column(.message, "is_from_me", "isFromMe", .column),
        Column(.message, "service", "service", .column),
        Column(.message, "handle_id", "handleID", .column),
        Column(.message, "date", "date", .column),
        Column(.message, "cache_has_attachments", "cacheHasAttachments", .column),
        Column(.message, MessagesCapability.attributedBody.column, "attributedBody", .capability(.attributedBody)),
        Column(.message, MessagesCapability.payloadData.column, "payloadData", .capability(.payloadData)),
        Column(.message, MessagesCapability.balloonBundleID.column, "balloonBundleID", .capability(.balloonBundleID)),
        Column(.message, MessagesCapability.isSent.column, "isSent", .capability(.isSent)),
        Column(.message, MessagesCapability.audioMessage.column, "isAudioMessage", .capability(.audioMessage)),
        Column(.message, MessagesCapability.retractionMetadata.column, "isRetracted", .capability(.retractionMetadata)),
        Column(.message, MessagesCapability.editMetadata.column, "dateEdited", .capability(.editMetadata)),
        Column(.message, MessagesCapability.deliveryState.column, "isDelivered", .capability(.deliveryState)),
        Column(.message, MessagesCapability.associatedMessageGUID.column, "associatedMessageGUID", .capability(.associatedMessageGUID)),
        Column(.message, MessagesCapability.threadOriginatorGUID.column, "threadOriginatorGUID", .capability(.threadOriginatorGUID)),
        Column(.message, "thread_originator_part", "threadOriginatorPart", .column)
    ]

    /// `chat`, in projection order. `participants` is a correlated subquery rather than a
    /// column, so it is appended by `chatProjection` and read at `participantsPosition`.
    public static let chatColumns: [Column] = [
        Column(.chat, "ROWID", "rowID", .identity),
        Column(.chat, "guid", "guid", .identity),
        Column(.chat, "chat_identifier", "chatIdentifier", .column),
        Column(.chat, "display_name", "displayName", .column),
        Column(.chat, "service_name", "serviceName", .column)
    ]

    /// `attachment`, in projection order — **moved here from `AttachmentJoinResolver` on
    /// 2026-09-26**, along with the `MessagesAttachment` type it fills, the statement that reads
    /// it and the presence rule that decides whether the statement can run at all.
    ///
    /// The reason is the one this file's header states: a Messages column name is written down
    /// here and nowhere else. The resolver carried its own list of six, plus its own
    /// `PRAGMA table_info` probe, plus its own `text`/`integer` column readers, and it said in a
    /// comment that this was a debt a later task owed. One place for a name is a fact; one place
    /// for a name **plus a comment recording that there is a second** is a fact with a countdown
    /// on it, because the second place fails silently and nothing points at it. IM-06's settling race is unchanged by any of this — the same statement,
    /// the same order, the same per-message deadline — and the resolver's own read-only
    /// connection still carries its own `PRAGMA query_only`.
    public static let attachmentColumns: [Column] = [
        Column(.attachment, "guid", "guid", .column),
        Column(.attachment, "filename", "filename", .column),
        Column(.attachment, "uti", "uti", .column),
        Column(.attachment, "mime_type", "mimeType", .column),
        Column(.attachment, "transfer_state", "transferState", .column),
        Column(.attachment, "total_bytes", "totalBytes", .column)
    ]

    // MARK: - The statements

    /// The highest `message.ROWID` in the database, or 0 when it is empty.
    ///
    /// IM-06's watermark. `max(ROWID)` and not `max(date)`: a row can arrive out of date
    /// order, and a watermark that skips a late row is a message nobody ever answers.
    public static func latestRowID() -> String {
        "SELECT coalesce(max(ROWID), 0) FROM message"
    }

    /// Messages after a watermark, optionally confined to one chat.
    ///
    /// The chat filter is a join rather than a column on `message`, because a row that
    /// belongs to two chats has to be findable in both. `ORDER BY ROWID ASC` is what
    /// makes a replay ordered: a GUID-keyed cache protects against the same row arriving
    /// twice, and the row id is what makes the *order* stable.
    public static func messages(schema: MessagesSchema, joinedToChat: Bool, filteredToChat: Bool) -> String {
        guard joinedToChat, let keys = messageJoinKeys(schema) else {
            return "SELECT \(projection(messageColumns, schema)) FROM message AS m "
                + "WHERE m.ROWID > ? ORDER BY m.ROWID ASC LIMIT ?"
        }
        var sql = "SELECT \(projection(messageColumns, schema)) FROM message AS m "
            + "JOIN chat_message_join AS j ON j.\(keys.message) = m.ROWID "
            + "JOIN chat AS c ON c.ROWID = j.\(keys.chat) WHERE m.ROWID > ?"
        if filteredToChat { sql += " AND c.guid = ?" }
        return sql + " ORDER BY m.ROWID ASC LIMIT ?"
    }

    /// `chat_message_join`'s (message, chat) key columns, in whichever spelling this
    /// database uses.
    ///
    /// macOS 27 renamed the keys to `message_id`/`chat_id` (measured on this Mac,
    /// 2026-09-30: `IMESSAGE_PAIR_NOW_JOIN` printed the probed names). The old spelling
    /// wins when both are present, so a fixture carrying both still reads the SQL the
    /// self-tests pin.
    public static func messageJoinKeys(_ schema: MessagesSchema) -> (message: String, chat: String)? {
        if schema.has("chat_message_join", "message_rowid"),
           schema.has("chat_message_join", "chat_rowid") {
            return ("message_rowid", "chat_rowid")
        }
        if schema.has("chat_message_join", "message_id"),
           schema.has("chat_message_join", "chat_id") {
            return ("message_id", "chat_id")
        }
        return nil
    }

    /// Whether `chat_message_join` can answer "which chats is this message in".
    public static func canJoinMessagesToChats(_ schema: MessagesSchema) -> Bool {
        messageJoinKeys(schema) != nil
    }

    /// One message by guid.
    public static func message(schema: MessagesSchema) -> String {
        "SELECT \(projection(messageColumns, schema)) FROM message AS m WHERE m.guid = ? LIMIT 1"
    }

    /// One chat by guid, with its participants.
    public static func chat(schema: MessagesSchema) -> String {
        "SELECT \(chatProjection(schema)) FROM chat AS c WHERE c.guid = ? LIMIT 1"
    }

    /// The most recently created chats, newest first.
    public static func chats(schema: MessagesSchema) -> String {
        "SELECT \(chatProjection(schema)) FROM chat AS c ORDER BY c.ROWID DESC LIMIT ?"
    }

    /// Every attachment joined to one `message.ROWID`, ordered by the attachment's own `ROWID`.
    ///
    /// **The order is the point and it is not cosmetic.** IM-06's settling race refetches a row
    /// until its join rows appear, and a watcher that reported a photo's caption plus its
    /// extensions in a different order on each refetch would deliver the same message twice
    /// with the attachments swapped. `ORDER BY a.ROWID ASC` is the same clause the resolver
    /// wrote before this statement moved here, unchanged.
    ///
    /// `?` is the `message.ROWID`. `attachment.ROWID` is used in the join and the order and
    /// cannot be projected as `NULL AS …`, because a rowid table always has one and
    /// `PRAGMA table_info` does not report it — which is why `canReadAttachments` asks about the
    /// columns it *can* see and the order rides on a rowid SQLite has never withheld.
    public static func attachments(schema: MessagesSchema) -> String {
        "SELECT \(projection(attachmentColumns, schema)) FROM message_attachment_join AS j "
            + "JOIN attachment AS a ON a.ROWID = j.attachment_rowid "
            + "WHERE j.message_rowid = ? ORDER BY a.ROWID ASC"
    }

    /// Whether this database can answer "which attachments is this message's" at all.
    ///
    /// **A conjunction of every name the statement above mentions**, which is the shape
    /// `canJoinMessagesToChats` and `participantsPresent` already use: a query that names a
    /// column the probe says is absent is a crash in a watcher on somebody's live history, so
    /// the answer has to be derivable from the probed schema rather than remembered.
    ///
    /// A database missing either table is not an error and not a refusal — it is
    /// `AttachmentResolution.joinTableAbsent`, which is a *different answer* from "this message
    /// had no attachments", and a caller that cares about attachments has to be able to say
    /// "this Mac cannot tell me".
    public static func canReadAttachments(_ schema: MessagesSchema) -> Bool {
        schema.has("message_attachment_join", "message_rowid")
            && schema.has("message_attachment_join", "attachment_rowid")
            && attachmentColumns.allSatisfy { $0.isPresent(in: schema) }
    }

    /// Where `participants` lands in a row: one past every projected chat column.
    ///
    /// Named rather than appended to `chatColumns`, because it is not a column of `chat`
    /// and putting it there would ask the projection for a `c.participants` that does not
    /// exist. The projection appends it and this is the other end of the same contract.
    public static let participantsPosition = Int32(chatColumns.count)

    // MARK: - Projection

    /// `m.guid AS guid`, or `NULL AS guid` when this database has no such column.
    public static func projection(_ columns: [Column], _ schema: MessagesSchema) -> String {
        columns.map { column in
            column.isPresent(in: schema)
                ? "\(column.table.rawValue).\(column.raw) AS \(column.alias)"
                : "NULL AS \(column.alias)"
        }
        .joined(separator: ", ")
    }

    /// `chat` plus `participants`, which is a join and not a column.
    public static func chatProjection(_ schema: MessagesSchema) -> String {
        var parts = [projection(chatColumns, schema)]
        parts.append(participantsSQL(schema) ?? "NULL AS participants")
        return parts.joined(separator: ", ")
    }

    /// Every `handle.uncanonicalized_id` joined to this chat, newline separated.
    ///
    /// Sorted in `chatRow` rather than here: a `group_concat` over an ordered subquery is
    /// an order SQLite does not promise, and IM-09 has to be able to say it resolved the
    /// same addresses twice.
    ///
    /// Nil when this database cannot answer it — the caller projects nothing and says
    /// so, which is the same degradation rule the message join uses.
    private static func participantsSQL(_ schema: MessagesSchema) -> String? {
        guard let keys = handleJoinKeys(schema),
              schema.has("handle", "ROWID"),
              schema.has("handle", "uncanonicalized_id") else { return nil }
        return """
        (SELECT group_concat(h.uncanonicalized_id, char(10)) FROM chat_handle_join AS hj \
        JOIN handle AS h ON h.ROWID = hj.\(keys.handle) WHERE hj.\(keys.chat) = c.ROWID) AS participants
        """
    }

    /// `chat_handle_join`'s (handle, chat) key columns, in whichever spelling this
    /// database uses. Same rename as the message join, measured on the same Mac on the
    /// same day — and the same reason IM-01's "participants empty on every chat" reads
    /// differently now: the probe could not read them, which is not the same as there
    /// being none.
    public static func handleJoinKeys(_ schema: MessagesSchema) -> (handle: String, chat: String)? {
        if schema.has("chat_handle_join", "handle_rowid"),
           schema.has("chat_handle_join", "chat_rowid") {
            return ("handle_rowid", "chat_rowid")
        }
        if schema.has("chat_handle_join", "handle_id"),
           schema.has("chat_handle_join", "chat_id") {
            return ("handle_id", "chat_id")
        }
        return nil
    }

    public static func participantsPresent(_ schema: MessagesSchema) -> Bool {
        handleJoinKeys(schema) != nil
            && schema.has("handle", "ROWID")
            && schema.has("handle", "uncanonicalized_id")
    }

    // MARK: - Decoding

    /// One `message` row, from a statement built out of `messageColumns`.
    public static func messageRow(_ statement: OpaquePointer) -> MessageRow {
        var row = MessageRow()
        row.rowID = integer(statement, messageColumns, "rowID") ?? 0
        row.guid = text(statement, messageColumns, "guid") ?? ""
        row.text = text(statement, messageColumns, "text")
        row.isFromMe = flag(statement, messageColumns, "isFromMe") ?? false
        row.service = text(statement, messageColumns, "service")
        row.handleID = integer(statement, messageColumns, "handleID")
        row.date = integer(statement, messageColumns, "date")
        row.attributedBody = data(statement, messageColumns, "attributedBody")
        row.payloadData = data(statement, messageColumns, "payloadData")
        row.balloonBundleID = text(statement, messageColumns, "balloonBundleID")
        row.isSent = flag(statement, messageColumns, "isSent")
        row.isRetracted = flag(statement, messageColumns, "isRetracted")
        row.dateEdited = integer(statement, messageColumns, "dateEdited")
        row.associatedMessageGUID = text(statement, messageColumns, "associatedMessageGUID")
        row.threadOriginatorGUID = text(statement, messageColumns, "threadOriginatorGUID")
        row.threadOriginatorPart = text(statement, messageColumns, "threadOriginatorPart")
        row.isDelivered = flag(statement, messageColumns, "isDelivered")
        row.cacheHasAttachments = flag(statement, messageColumns, "cacheHasAttachments")
        row.isAudioMessage = flag(statement, messageColumns, "isAudioMessage")
        return row
    }

    /// One `chat` row, from a statement built out of `chatColumns` plus `participants`.
    public static func chatRow(_ statement: OpaquePointer) -> ChatRow {
        var row = ChatRow()
        row.rowID = integer(statement, chatColumns, "rowID") ?? 0
        row.guid = text(statement, chatColumns, "guid") ?? ""
        row.chatIdentifier = text(statement, chatColumns, "chatIdentifier")
        row.displayName = text(statement, chatColumns, "displayName")
        row.serviceName = text(statement, chatColumns, "serviceName")
        let joined = joinedText(statement) ?? ""
        row.participants = joined
            .split(separator: "\n")
            .map { String($0) }
            .filter { !$0.isEmpty }
            .sorted()
        return row
    }

    /// One `attachment` row, from a statement built out of `attachmentColumns`.
    public static func attachmentRow(_ statement: OpaquePointer) -> MessagesAttachment {
        var attachment = MessagesAttachment()
        attachment.guid = text(statement, attachmentColumns, "guid") ?? ""
        attachment.filename = text(statement, attachmentColumns, "filename")
        attachment.uti = text(statement, attachmentColumns, "uti")
        attachment.mimeType = text(statement, attachmentColumns, "mimeType")
        attachment.transferState = integer(statement, attachmentColumns, "transferState")
        attachment.totalBytes = integer(statement, attachmentColumns, "totalBytes")
        return attachment
    }

    // MARK: - Column readers
    //
    // A column that was projected as `NULL` and a column the row itself holds as NULL
    // read the same way. That is deliberate: a watcher can act on "the database cannot
    // answer this", which is `MessagesCapabilities`, and must not also have to reason
    // about "this particular message has no value here".

    private static func index(of alias: String, in columns: [Column]) -> Int32? {
        guard let position = columns.firstIndex(where: { $0.alias == alias }) else { return nil }
        return Int32(position)
    }

    public static func text(_ statement: OpaquePointer, _ columns: [Column], _ alias: String) -> String? {
        guard let column = index(of: alias, in: columns),
              let value = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: value)
    }

    public static func integer(_ statement: OpaquePointer, _ columns: [Column], _ alias: String) -> Int64? {
        guard let column = index(of: alias, in: columns) else { return nil }
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(statement, column)
    }

    /// A SQLite integer as a flag. Anything non-zero is true, which is what the `DEFAULT
    /// 0` columns and Apple's own `is_*` columns mean.
    public static func flag(_ statement: OpaquePointer, _ columns: [Column], _ alias: String) -> Bool? {
        integer(statement, columns, alias).map { $0 != 0 }
    }

    /// The `participants` subquery's value, newline separated by `group_concat`.
    public static func joinedText(_ statement: OpaquePointer) -> String? {
        guard let value = sqlite3_column_text(statement, participantsPosition) else { return nil }
        return String(cString: value)
    }

    public static func data(_ statement: OpaquePointer, _ columns: [Column], _ alias: String) -> Data? {
        guard let column = index(of: alias, in: columns) else { return nil }
        let length = Int(sqlite3_column_bytes(statement, column))
        guard length > 0, let bytes = sqlite3_column_blob(statement, column) else { return nil }
        return Data(bytes: bytes, count: length)
    }
}
