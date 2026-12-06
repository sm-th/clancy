import Foundation
import SQLite3

struct Reading {
    let id: Int64
    let app: String
    let bundleID: String
    let text: String
    let firstSeen: Double
    let lastSeen: Double
}

final class Archive {
    let id: String
    private let handle: OpaquePointer

    init(path: String) throws {
        var db: OpaquePointer?
        let result = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        guard result == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw Self.error("open archive read-only", result)
        }
        do {
            let timeout = sqlite3_busy_timeout(db, 5_000)
            guard timeout == SQLITE_OK else { throw Self.error("set archive timeout", timeout) }
            id = try Self.query(db, "SELECT archive_id FROM clancy_archive_v1", operation: "read archive identity") { statement in
                guard try Self.step(statement), let id = Self.text(statement, 0), !id.isEmpty,
                      try Self.step(statement) == false else {
                    throw WatcherError("The archive does not have exactly one valid identity.")
                }
                return id
            }
        } catch {
            sqlite3_close(db)
            throw error
        }
        handle = db
    }

    deinit { sqlite3_close(handle) }

    func lastReadingID() throws -> Int64 {
        try Self.query(handle, "SELECT id FROM clancy_export_v1 ORDER BY id DESC LIMIT 1", operation: "find latest finalized reading") { statement in
            guard try Self.step(statement) else { return 0 }
            return sqlite3_column_int64(statement, 0)
        }
    }

    func readings(after cursor: Int64, through end: Int64) throws -> [Reading] {
        try Self.query(handle, """
            SELECT id, app_name, bundle_id, text, first_seen, last_seen
            FROM clancy_export_v1 WHERE id > ?1 AND id <= ?2 ORDER BY id LIMIT 64
            """, operation: "read finalized readings") { statement in
            for (index, value) in [(Int32(1), cursor), (Int32(2), end)] {
                let code = sqlite3_bind_int64(statement, index, value)
                guard code == SQLITE_OK else { throw Self.error("bind reading range", code) }
            }
            var readings: [Reading] = []
            while try Self.step(statement) {
                let id = sqlite3_column_int64(statement, 0)
                let firstSeen = sqlite3_column_double(statement, 4)
                let lastSeen = sqlite3_column_double(statement, 5)
                guard let app = Self.text(statement, 1), let bundleID = Self.text(statement, 2),
                      let text = Self.text(statement, 3), !text.isEmpty,
                      sqlite3_column_type(statement, 4) != SQLITE_NULL,
                      sqlite3_column_type(statement, 5) != SQLITE_NULL,
                      firstSeen.isFinite, lastSeen.isFinite, lastSeen >= firstSeen,
                      (lastSeen - firstSeen).isFinite else {
                    throw WatcherError("The archive contains an invalid finalized reading (ID \(id)).")
                }
                readings.append(Reading(id: id, app: app, bundleID: bundleID, text: text, firstSeen: firstSeen, lastSeen: lastSeen))
            }
            return readings
        }
    }

    private static func query<T>(_ db: OpaquePointer, _ sql: String, operation: String, body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw error(operation, code) }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private static func step(_ statement: OpaquePointer) throws -> Bool {
        let code = sqlite3_step(statement)
        switch code {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw error("read archive", code)
        }
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let bytes = sqlite3_column_text(statement, column) else { return nil }
        let length = Int(sqlite3_column_bytes(statement, column))
        return String(bytes: UnsafeBufferPointer(start: bytes, count: length), encoding: .utf8)
    }

    private static func error(_ operation: String, _ code: Int32) -> WatcherError {
        WatcherError("Could not \(operation) (SQLite \(code)). Clancy must have opened the archive with export support.")
    }
}
