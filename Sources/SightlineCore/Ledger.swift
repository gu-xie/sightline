import CSQLite
import Foundation

/// The only disk-backed values are strongly typed accounting and operation
/// metadata. Prompts, titles, tool arguments, returned text and media have no column.
public struct ThreadOperation: Codable, Identifiable, Equatable {
    public enum Stage: String, Codable { case sending, unknown, queued, watching, completed, waiting, interrupted, failed }
    public let id: UUID
    public let date: Date
    public let scope: String
    public let kind: VoiceTool
    public var threadID: String?
    public var runID: String?
    public var stage: Stage
    public var unread: Bool
    public init(scope: String, kind: VoiceTool, threadID: String? = nil, runID: String? = nil) {
        id = UUID()
        date = Date()
        self.scope = scope
        self.kind = kind
        self.threadID = threadID
        self.runID = runID
        stage = .sending
        unread = false
    }
}

public enum LedgerError: LocalizedError {
    case unavailable
    public var errorDescription: String? { "The local usage ledger is unavailable. Check storage and permissions." }
}

/// Use from the owning coordinator only. A single SQLite statement atomically
/// replaces each cumulative snapshot. A pending mutation is durable before the call.
public final class Ledger {
    private var db: OpaquePointer?
    private enum Table: String {
        case usage, operations
    }
    public init(url: URL? = nil) throws {
        if let url {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard sqlite3_open_v2(url?.path ?? ":memory:", &db,
                              SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
        else { throw LedgerError.unavailable }
        sqlite3_busy_timeout(db, 50)
        let schema = """
        PRAGMA trusted_schema = OFF;
        PRAGMA synchronous = FULL;
        CREATE TABLE IF NOT EXISTS usage(id TEXT PRIMARY KEY, ts REAL NOT NULL, metadata BLOB NOT NULL);
        CREATE INDEX IF NOT EXISTS usage_ts ON usage(ts);
        CREATE TABLE IF NOT EXISTS operations(id TEXT PRIMARY KEY, ts REAL NOT NULL, metadata BLOB NOT NULL);
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else { throw LedgerError.unavailable }
        if let url {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
    deinit { sqlite3_close_v2(db) }

    public func save(_ row: UsageRecord) throws { try put(.usage, row, row.id, row.date) }
    public func save(_ row: ThreadOperation) throws { try put(.operations, row, row.id, row.date) }
    public func usage(since date: Date = .distantPast) throws -> [UsageRecord] { try rows(.usage, since: date) }
    public func operations() throws -> [ThreadOperation] { try rows(.operations, since: .distantPast) }

    /// A known HTTP rejection voids only the reservation made just before sending.
    public func voidReservation(_ row: UsageRecord) throws {
        guard row.estimated else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM usage WHERE id = ?", -1, &statement, nil) == SQLITE_OK
            else { throw LedgerError.unavailable }
        defer { sqlite3_finalize(statement) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, row.id.uuidString, -1, copy) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE else { throw LedgerError.unavailable }
    }

    private func put<T: Encodable>(_ table: Table, _ row: T, _ id: UUID, _ date: Date) throws {
        let data = try JSONEncoder().encode(row)
        var statement: OpaquePointer?
        let sql = """
        INSERT INTO \(table.rawValue)(id,ts,metadata) VALUES(?,?,?)
        ON CONFLICT(id) DO UPDATE SET metadata=excluded.metadata;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw LedgerError.unavailable }
        defer { sqlite3_finalize(statement) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, id.uuidString, -1, copy) == SQLITE_OK,
              sqlite3_bind_double(statement, 2, date.timeIntervalSince1970) == SQLITE_OK,
              data.withUnsafeBytes({ sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32(data.count), copy) }) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE else { throw LedgerError.unavailable }
    }
    private func rows<T: Decodable>(_ table: Table, since: Date) throws -> [T] {
        var statement: OpaquePointer?
        let sql = "SELECT metadata FROM \(table.rawValue) WHERE ts >= ? ORDER BY ts DESC"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw LedgerError.unavailable }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_double(statement, 1, since.timeIntervalSince1970) == SQLITE_OK else { throw LedgerError.unavailable }
        var results: [T] = []
        let decoder = JSONDecoder()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return results
            case SQLITE_ROW:
                guard let blob = sqlite3_column_blob(statement, 0) else { throw LedgerError.unavailable }
                let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 0)))
                results.append(try decoder.decode(T.self, from: data))
            default: throw LedgerError.unavailable
            }
        }
    }
}
