import Foundation
import SQLite3
import Darwin

extension TaskStore {
    static func readRows(from db: OpaquePointer) throws -> [AgentTask] {
            let version = try Self.integer(db, "PRAGMA user_version")
            // A diagnostic v1 snapshot may already carry the recognized optional
            // column without an authority marker. Read it when present; a genuine
            // old schema still projects nil. Reading never upgrades or marks it.
            let pendingColumn: String
            if version >= 3 { pendingColumn = "pending_interaction" }
            else {
                pendingColumn = try Self.stringColumn(db, "PRAGMA table_info(task)", column: 1)
                    .contains("pending_interaction") ? "pending_interaction" : "NULL"
            }
            let statement = try Self.prepare(db, "SELECT \(Self.columns),\(pendingColumn),\(version >= 5 ? "metadata_encoding_version" : "0"),delivery,delivery_attempts,revision FROM task ORDER BY sort_order,id")
            defer { sqlite3_finalize(statement) }
            var tasks: [AgentTask] = []
            var code = sqlite3_step(statement)
            while code == SQLITE_ROW {
                func required(_ column: Int32) throws -> String {
                    guard let value = try Self.text(statement, column) else { throw TaskStoreError.invalidRecord }
                    return value
                }
                func optionalDate(_ column: Int32) throws -> Date? {
                    if sqlite3_column_type(statement, column) == SQLITE_NULL { return nil }
                    guard [SQLITE_FLOAT, SQLITE_INTEGER].contains(sqlite3_column_type(statement, column)),
                          sqlite3_column_double(statement, column).isFinite else { throw TaskStoreError.invalidRecord }
                    return Date(timeIntervalSince1970: sqlite3_column_double(statement, column))
                }
                guard let status = AgentTaskStatus(rawValue: try required(1)) else { throw TaskStoreError.invalidRecord }
                let id = try required(0)
                guard !id.isEmpty, sqlite3_column_type(statement, 15) == SQLITE_INTEGER,
                      sqlite3_column_int64(statement, 15) == Int64(tasks.count),
                      [SQLITE_FLOAT, SQLITE_INTEGER].contains(sqlite3_column_type(statement, 16)),
                      sqlite3_column_double(statement, 16).isFinite else { throw TaskStoreError.invalidRecord }
                let artifactsStatement = try Self.prepare(db,
                    "SELECT path,ordinal,added_at,kind,title,\(version >= 4 ? "encoding_version" : "0") FROM task_artifact WHERE task_id=? ORDER BY ordinal")
                defer { sqlite3_finalize(artifactsStatement) }
                try Self.bind(artifactsStatement, [.text(id)])
                var artifactRecords: [AgentArtifact] = []
                var artifactCode = sqlite3_step(artifactsStatement)
                while artifactCode == SQLITE_ROW {
                    guard let path = try Self.text(artifactsStatement, 0),
                          sqlite3_column_type(artifactsStatement, 1) == SQLITE_INTEGER,
                          sqlite3_column_int64(artifactsStatement, 1) == Int64(artifactRecords.count),
                          sqlite3_column_type(artifactsStatement, 2) == SQLITE_INTEGER,
                          sqlite3_column_type(artifactsStatement, 5) == SQLITE_INTEGER,
                          [0, 1].contains(sqlite3_column_int64(artifactsStatement, 5)),
                          let kind = try Self.text(artifactsStatement, 3) else { throw TaskStoreError.invalidRecord }
                    let title = try Self.text(artifactsStatement, 4)
                    let encoding = sqlite3_column_int64(artifactsStatement, 5)
                    if encoding == 0 {
                        // Every historical kind/title is neutral, including exact prefix collisions.
                        artifactRecords.append(AgentArtifact(path))
                    } else if kind.hasPrefix("artifact-v1:") {
                        let semantic = String(kind.dropFirst("artifact-v1:".count))
                        guard !semantic.isEmpty, !semantic.utf8.contains(0) else { throw TaskStoreError.invalidRecord }
                        artifactRecords.append(AgentArtifact(path, kind: semantic, title: title))
                    } else {
                        // Only the explicitly owned encoding domain can reject malformed/future data.
                        throw TaskStoreError.invalidRecord
                    }
                    artifactCode = sqlite3_step(artifactsStatement)
                }
                guard artifactCode == SQLITE_DONE else { throw TaskStoreError.sqlite(artifactCode) }
                guard sqlite3_column_type(statement, 25) == SQLITE_INTEGER,
                      [0, 1, 2, 3].contains(sqlite3_column_int64(statement, 25)) else { throw TaskStoreError.invalidRecord }
                let encoding = sqlite3_column_int64(statement, 25)
                let metadataOwned = encoding >= 1
                let origin: TaskOrigin?
                let userWords: String?
                let startedAt: Date?
                let finishedAt: Date?
                if metadataOwned {
                    guard sqlite3_column_type(statement, 20) == SQLITE_TEXT,
                          sqlite3_column_type(statement, 21) == SQLITE_TEXT else { throw TaskStoreError.invalidRecord }
                    let originText = try required(20)
                    let wordsText = try required(21)
                    origin = originText.isEmpty ? nil : try Self.decode(TaskOrigin.self, originText)
                    userWords = wordsText.isEmpty ? nil : wordsText
                    startedAt = try optionalDate(22)
                    finishedAt = try optionalDate(23)
                } else {
                    // All old reserved bytes, including typed-looking/prefix collisions,
                    // remain neutral and are never decoded as authored instructions.
                    origin = nil; userWords = nil; startedAt = nil; finishedAt = nil
                }
                let delivery: TaskDelivery?
                let deliveryAttempts: Int
                if encoding >= 2 {
                    guard sqlite3_column_type(statement, 26) == SQLITE_TEXT,
                          sqlite3_column_type(statement, 27) == SQLITE_INTEGER,
                          sqlite3_column_int64(statement, 27) >= 0,
                          let attempts = Int(exactly: sqlite3_column_int64(statement, 27)) else { throw TaskStoreError.invalidRecord }
                    let raw = try required(26)
                    guard raw.isEmpty || TaskDelivery(rawValue: raw) != nil else { throw TaskStoreError.invalidRecord }
                    delivery = raw.isEmpty ? nil : TaskDelivery(rawValue: raw)
                    deliveryAttempts = attempts
                } else {
                    // Even an exact old enum-word collision remains unowned.
                    delivery = nil; deliveryAttempts = 0
                }
                let revision: Int
                if encoding == 3 {
                    guard sqlite3_column_type(statement, 28) == SQLITE_INTEGER,
                          sqlite3_column_int64(statement, 28) >= 0,
                          let value = Int(exactly: sqlite3_column_int64(statement, 28)) else { throw TaskStoreError.invalidRecord }
                    revision = value
                } else {
                    // Raw revision bytes from every prior encoding remain wholly opaque.
                    revision = 0
                }
                var task = AgentTask(id: id, objective: try required(4), source: try required(2),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 16)),
                    contextReferences: try Self.decode([String].self, required(6)), status: status,
                    progress: try required(5), result: try Self.text(statement, 17), artifacts: artifactRecords.map(\.value),
                    tool: try Self.text(statement, 7), arguments: try Self.decode([String: String].self, required(8)),
                    meetingID: try Self.uuid(Self.text(statement, 9)), backend: try required(3),
                    failure: try Self.text(statement, 18), acpCLI: try required(10),
                    compatibilityCommand: try Self.text(statement, 11), compatibilityCLI: try Self.text(statement, 12),
                    compatibilityDirectory: try Self.text(statement, 13), scheduleID: try Self.uuid(Self.text(statement, 14)),
                    durability: try Self.text(statement, 19).map { try Self.decode(TaskDurability.self, $0) },
                    pendingInteraction: try Self.text(statement, 24).map { try Self.decode(TaskPendingInteraction.self, $0) },
                    origin: origin, userWords: userWords, revision: revision,
                    startedAt: startedAt, finishedAt: finishedAt,
                    delivery: delivery, deliveryAttempts: deliveryAttempts)
                task.artifactRecords = artifactRecords
                tasks.append(task)
                code = sqlite3_step(statement)
            }
            guard code == SQLITE_DONE else { throw TaskStoreError.sqlite(code) }
            try validate(tasks)
            return tasks
    }

    func integrityProblems() throws -> [String] {
        try withConnection { db in
            var problems: [String] = []
            for sql in ["PRAGMA integrity_check", "PRAGMA foreign_key_check"] {
                let statement = try Self.prepare(db, sql)
                defer { sqlite3_finalize(statement) }
                var code = sqlite3_step(statement)
                while code == SQLITE_ROW {
                    let value = try Self.text(statement, 0) ?? "invalid"
                    if sql.contains("foreign_key") || value != "ok" { problems.append(value) }
                    code = sqlite3_step(statement)
                }
                guard code == SQLITE_DONE else { throw TaskStoreError.sqlite(code) }
            }
            return problems
        }
    }

    static func hasTaskDelivery(_ task: AgentTask) -> Bool {
        task.delivery != nil || task.deliveryAttempts > 0
    }

    static func hasTaskEncoding(_ task: AgentTask) -> Bool {
        hasTaskMetadata(task) || hasTaskDelivery(task) || task.revision > 0
    }

    static func hasTaskMetadata(_ task: AgentTask) -> Bool {
        task.origin != nil || task.userWords != nil || task.startedAt != nil || task.finishedAt != nil
    }

    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(type, from: Data(text.utf8))
    }

    static func uuid(_ text: String?) throws -> UUID? {
        guard let text else { return nil }
        guard let id = UUID(uuidString: text) else { throw TaskStoreError.invalidRecord }
        return id
    }

    static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw TaskStoreError.sqlite(code) }
        return statement
    }

    static func bind(_ statement: OpaquePointer, _ values: [SQLValue]) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case .integer(let value): code = sqlite3_bind_int64(statement, index, value)
            case .real(let value): code = sqlite3_bind_double(statement, index, value)
            case .optionalText(nil): code = sqlite3_bind_null(statement, index)
            case .text(let value), .optionalText(.some(let value)):
                guard value.utf8.count <= Int(Int32.max) else { throw TaskStoreError.invalidRecord }
                code = value.withCString { sqlite3_bind_text(statement, index, $0, Int32(value.utf8.count), transient) }
            }
            guard code == SQLITE_OK else { throw TaskStoreError.sqlite(code) }
        }
    }

    static func exec(_ db: OpaquePointer, _ sql: String) throws {
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw TaskStoreError.sqlite(code) }
    }

    static func run(_ db: OpaquePointer, _ sql: String, _ values: [SQLValue] = []) throws {
        let statement = try prepare(db, sql)
        defer { sqlite3_finalize(statement) }
        try bind(statement, values)
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE else { throw TaskStoreError.sqlite(code) }
    }

    static func integer(_ db: OpaquePointer, _ sql: String) throws -> Int64 {
        let statement = try prepare(db, sql)
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_ROW else { throw TaskStoreError.sqlite(code) }
        return sqlite3_column_int64(statement, 0)
    }

    static func stringColumn(_ db: OpaquePointer, _ sql: String, _ values: [SQLValue] = [],
                             column: Int32 = 0) throws -> [String] {
        let statement = try prepare(db, sql)
        defer { sqlite3_finalize(statement) }
        try bind(statement, values)
        var result: [String] = []
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            guard let value = try text(statement, column) else { throw TaskStoreError.invalidRecord }
            result.append(value)
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else { throw TaskStoreError.sqlite(code) }
        return result
    }

    static func text(_ statement: OpaquePointer, _ column: Int32) throws -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT else { throw TaskStoreError.invalidRecord }
        let count = Int(sqlite3_column_bytes(statement, column))
        if count == 0 { return "" }
        guard let raw = sqlite3_column_text(statement, column),
              let value = String(bytes: UnsafeBufferPointer(start: raw, count: count), encoding: .utf8) else {
            throw TaskStoreError.invalidRecord
        }
        return value
    }

    static func transaction<T>(_ db: OpaquePointer, _ body: () throws -> T) throws -> T {
        try exec(db, "BEGIN IMMEDIATE")
        do {
            let value = try body()
            try exec(db, "COMMIT")
            return value
        } catch {
            try? exec(db, "ROLLBACK")
            throw error
        }
    }
}
