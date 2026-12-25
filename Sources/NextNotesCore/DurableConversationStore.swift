import Foundation
import SQLite3

/// SQLite WAL-backed durable store for conversations, turns, execution checkpoints,
/// ACP receipts, pending approvals, request deduplication, and deletion tombstones
/// (Roadmap 04 G2: DS-00…DS-12). Runs all SQLite I/O off `@MainActor`.
public actor DurableConversationStore {
    public static let shared = DurableConversationStore()

    /// Reference-counted wrapper so `sqlite3_close` runs safely in `deinit` under Swift 6
    /// strict concurrency without touching actor-isolated `OpaquePointer?` from `nonisolated deinit`.
    private final class SQLiteHandleBox: @unchecked Sendable {
        var handle: OpaquePointer?
        deinit {
            if let handle { sqlite3_close(handle) }
        }
    }

    private let dbBox = SQLiteHandleBox()
    private var db: OpaquePointer? {
        get { dbBox.handle }
        set { dbBox.handle = newValue }
    }
    private let databaseURL: URL
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(databaseURL: URL? = nil) {
        if let databaseURL {
            self.databaseURL = databaseURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.databaseURL = support
                .appendingPathComponent("Next Notes", isDirectory: true)
                .appendingPathComponent("durable-conversations.sqlite")
        }
    }

    private func openIfNeeded() throws {
        if db != nil { return }
        let dir = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &handle,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK, let handle else {
            throw NSError(domain: "DurableConversationStore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to open durable conversation database."])
        }
        db = handle
        try execute("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS conversations (
                conversation_id TEXT PRIMARY KEY,
                capture_session_id TEXT,
                title TEXT NOT NULL DEFAULT '',
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS conversation_tombstones (
                conversation_id TEXT PRIMARY KEY,
                deleted_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS turns (
                turn_id TEXT PRIMARY KEY,
                conversation_id TEXT NOT NULL,
                request_id TEXT NOT NULL UNIQUE,
                role TEXT NOT NULL,
                content TEXT NOT NULL,
                created_at REAL NOT NULL,
                is_compacted INTEGER NOT NULL DEFAULT 0,
                original_retained INTEGER NOT NULL DEFAULT 1
            );
            CREATE INDEX IF NOT EXISTS idx_turns_conversation ON turns(conversation_id, created_at);
            CREATE TABLE IF NOT EXISTS checkpoints (
                checkpoint_id TEXT PRIMARY KEY,
                conversation_id TEXT NOT NULL,
                task_id TEXT NOT NULL,
                step_index INTEGER NOT NULL,
                phase TEXT NOT NULL,
                acp_receipt_id TEXT,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS pending_approvals (
                approval_id TEXT PRIMARY KEY,
                conversation_id TEXT NOT NULL,
                task_id TEXT NOT NULL,
                tool_id TEXT NOT NULL,
                summary TEXT NOT NULL,
                arguments_json TEXT NOT NULL,
                created_at REAL NOT NULL
            );
            """)
    }

    private func execute(_ sql: String) throws {
        guard let db else { return }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw NSError(domain: "DurableConversationStore", code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    /// Records a durable turn if its `requestID` has not been seen and its conversation is
    /// not tombstoned. Returns `true` when admitted, `false` when deduplicated or tombstoned.
    public func appendTurn(_ turn: DurableTurnRecord, captureSessionID: String? = nil) throws -> Bool {
        try openIfNeeded()
        if try isDeleted(conversationID: turn.conversationID) {
            return false
        }
        guard let db else { return false }
        let now = turn.createdAt
        let upsertConv = """
            INSERT INTO conversations (conversation_id, capture_session_id, created_at, updated_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(conversation_id) DO UPDATE SET
                capture_session_id = COALESCE(excluded.capture_session_id, conversations.capture_session_id),
                updated_at = MAX(conversations.updated_at, excluded.updated_at);
            """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, upsertConv, -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, turn.conversationID, -1, transient)
            if let captureSessionID {
                sqlite3_bind_text(stmt, 2, captureSessionID, -1, transient)
            } else {
                sqlite3_bind_null(stmt, 2)
            }
            sqlite3_bind_double(stmt, 3, now)
            sqlite3_bind_double(stmt, 4, now)
            sqlite3_step(stmt)
        }

        let insertTurn = """
            INSERT OR IGNORE INTO turns
            (turn_id, conversation_id, request_id, role, content, created_at, is_compacted, original_retained)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """
        var turnStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, insertTurn, -1, &turnStmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(turnStmt) }
        sqlite3_bind_text(turnStmt, 1, turn.turnID, -1, transient)
        sqlite3_bind_text(turnStmt, 2, turn.conversationID, -1, transient)
        sqlite3_bind_text(turnStmt, 3, turn.requestID, -1, transient)
        sqlite3_bind_text(turnStmt, 4, turn.role, -1, transient)
        sqlite3_bind_text(turnStmt, 5, turn.content, -1, transient)
        sqlite3_bind_double(turnStmt, 6, turn.createdAt)
        sqlite3_bind_int(turnStmt, 7, turn.isCompacted ? 1 : 0)
        sqlite3_bind_int(turnStmt, 8, turn.originalRetained ? 1 : 0)
        guard sqlite3_step(turnStmt) == SQLITE_DONE else { return false }
        return sqlite3_changes(db) > 0
    }

    public func turns(for conversationID: String, limit: Int = 200) throws -> [DurableTurnRecord] {
        try openIfNeeded()
        guard let db else { return [] }
        let sql = """
            SELECT turn_id, conversation_id, request_id, role, content, created_at, is_compacted, original_retained
            FROM turns WHERE conversation_id = ? ORDER BY created_at ASC LIMIT ?;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, conversationID, -1, transient)
        sqlite3_bind_int(stmt, 2, Int32(limit))
        var rows: [DurableTurnRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(DurableTurnRecord(
                turnID: String(cString: sqlite3_column_text(stmt, 0)),
                conversationID: String(cString: sqlite3_column_text(stmt, 1)),
                requestID: String(cString: sqlite3_column_text(stmt, 2)),
                role: String(cString: sqlite3_column_text(stmt, 3)),
                content: String(cString: sqlite3_column_text(stmt, 4)),
                createdAt: sqlite3_column_double(stmt, 5),
                isCompacted: sqlite3_column_int(stmt, 6) != 0,
                originalRetained: sqlite3_column_int(stmt, 7) != 0
            ))
        }
        return rows
    }

    /// Permanently deletes a conversation and writes a tombstone so legacy JSON imports
    /// can never resurrect it (DS-05).
    public func deleteConversation(_ conversationID: String, now: TimeInterval = Date().timeIntervalSince1970) throws {
        try openIfNeeded()
        guard let db else { return }
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            for sql in [
                "DELETE FROM turns WHERE conversation_id = ?;",
                "DELETE FROM checkpoints WHERE conversation_id = ?;",
                "DELETE FROM pending_approvals WHERE conversation_id = ?;",
                "DELETE FROM conversations WHERE conversation_id = ?;",
            ] {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(stmt) }
                    sqlite3_bind_text(stmt, 1, conversationID, -1, transient)
                    sqlite3_step(stmt)
                }
            }
            var tombStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "INSERT OR REPLACE INTO conversation_tombstones (conversation_id, deleted_at) VALUES (?, ?);",
                -1, &tombStmt, nil
            ) == SQLITE_OK {
                defer { sqlite3_finalize(tombStmt) }
                sqlite3_bind_text(tombStmt, 1, conversationID, -1, transient)
                sqlite3_bind_double(tombStmt, 2, now)
                sqlite3_step(tombStmt)
            }
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    public func isDeleted(conversationID: String) throws -> Bool {
        try openIfNeeded()
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT 1 FROM conversation_tombstones WHERE conversation_id = ? LIMIT 1;",
            -1, &stmt, nil
        ) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, conversationID, -1, transient)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    public func saveCheckpoint(_ checkpoint: ExecutionCheckpointRecord) throws {
        try openIfNeeded()
        guard let db else { return }
        let sql = """
            INSERT OR REPLACE INTO checkpoints
            (checkpoint_id, conversation_id, task_id, step_index, phase, acp_receipt_id, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, checkpoint.checkpointID, -1, transient)
        sqlite3_bind_text(stmt, 2, checkpoint.conversationID, -1, transient)
        sqlite3_bind_text(stmt, 3, checkpoint.taskID, -1, transient)
        sqlite3_bind_int(stmt, 4, Int32(checkpoint.stepIndex))
        sqlite3_bind_text(stmt, 5, checkpoint.phase, -1, transient)
        if let receipt = checkpoint.acpReceiptID {
            sqlite3_bind_text(stmt, 6, receipt, -1, transient)
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        sqlite3_bind_double(stmt, 7, checkpoint.updatedAt)
        sqlite3_step(stmt)
    }

    public func savePendingApproval(_ approval: PendingApprovalRecord) throws {
        try openIfNeeded()
        guard let db else { return }
        let sql = """
            INSERT OR REPLACE INTO pending_approvals
            (approval_id, conversation_id, task_id, tool_id, summary, arguments_json, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, approval.approvalID, -1, transient)
        sqlite3_bind_text(stmt, 2, approval.conversationID, -1, transient)
        sqlite3_bind_text(stmt, 3, approval.taskID, -1, transient)
        sqlite3_bind_text(stmt, 4, approval.toolID, -1, transient)
        sqlite3_bind_text(stmt, 5, approval.summary, -1, transient)
        sqlite3_bind_text(stmt, 6, approval.argumentsJSON, -1, transient)
        sqlite3_bind_double(stmt, 7, approval.createdAt)
        sqlite3_step(stmt)
    }

    public func clearPendingApproval(approvalID: String) throws {
        try openIfNeeded()
        guard let db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM pending_approvals WHERE approval_id = ?;", -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, approvalID, -1, transient)
            sqlite3_step(stmt)
        }
    }

    /// Idempotent single-transaction migration from legacy JSON conversation history.
    public func migrateLegacyTurns(_ legacyTurns: [DurableTurnRecord]) throws -> Int {
        try openIfNeeded()
        var imported = 0
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            for turn in legacyTurns {
                if try appendTurn(turn) {
                    imported += 1
                }
            }
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
        return imported
    }
}
