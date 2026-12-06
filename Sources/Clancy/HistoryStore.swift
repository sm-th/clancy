import CoreGraphics
import Darwin
import Foundation
import SQLite3

struct Reading: Identifiable, Sendable {
    let id: Int64
    let appName: String
    let bundleID: String
    let text: String
    let firstSeen: Date
    let lastSeen: Date
}

enum HistoryStoreError: LocalizedError {
    case invalidLocation
    case storage(operation: String, code: Int32)
    case database(operation: String, code: Int32)
    case walUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidLocation:
            return "History needs a local database file."
        case let .storage(operation, code):
            let reason = NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription
            return "\(operation) failed: \(reason)"
        case let .database(operation, code):
            return "\(operation) failed: \(String(cString: sqlite3_errstr(code))) (SQLite \(code))."
        case .walUnavailable:
            return "History could not enable write-ahead logging."
        }
    }
}

actor HistoryStore {
    let url: URL
    private let connection: Connection
    private let previewLimit: Int64
    private var tail: (episode: UUID, id: Int64, normalized: String?)?

    init(url: URL, previewLimit: Int64 = 1_000, recoverInterruptedObservation: Bool = false) throws {
        let path = url.path
        guard url.isFileURL, !path.isEmpty, !path.utf8.contains(0) else {
            throw HistoryStoreError.invalidLocation
        }
        try Self.prepareDirectory(url.deletingLastPathComponent())
        try Self.prepareFiles(at: path)
        let connection = try Connection(path: path)
        try connection.configure(recoverInterruptedObservation: recoverInterruptedObservation)
        self.connection = connection
        self.previewLimit = max(0, previewLimit)
        self.url = url
    }

    func record(episode: UUID, appName: String, bundleID: String, text: String, at: Date,
                image: CGImage? = nil, previousLastConfirmed: Date? = nil) throws -> Int64 {
        let normalized = Self.normalized(text)
        if image == nil, let tail, tail.episode == episode, let previous = tail.normalized,
           previous.utf8.elementsEqual(normalized.utf8) {
            let confirmed = max(at, previousLastConfirmed ?? at)
            if try updateConfirmation(id: tail.id, at: confirmed) { return tail.id }
        }

        let jpeg = image.flatMap(FrameJPEG.encode)
        guard !normalized.isEmpty || jpeg != nil else {
            if let tail { try finish(id: tail.id, at: previousLastConfirmed) }
            return 0
        }
        let operation = "Recording history"
        let id = try connection.transaction {
            if let tail, let previousLastConfirmed {
                _ = try updateConfirmation(id: tail.id, at: previousLastConfirmed)
            }
            let id = try connection.statement("""
                INSERT INTO readings (app_name, bundle_id, text, first_seen, last_seen)
                VALUES (?1, ?2, ?3, ?4, ?4)
                """, operation) { statement in
                try Connection.bind(appName, to: 1, in: statement, operation)
                try Connection.bind(bundleID, to: 2, in: statement, operation)
                try Connection.bind(normalized.isEmpty ? "" : text, to: 3, in: statement, operation)
                try Connection.check(sqlite3_bind_double(statement, 4, at.timeIntervalSince1970), operation)
                try Connection.finish(statement, operation)
                return sqlite3_last_insert_rowid(connection.handle)
            }
            if let jpeg {
                try jpeg.withUnsafeBytes { raw in
                    try connection.statement("INSERT INTO previews (reading_id, jpeg) VALUES (?1, ?2)", operation) { statement in
                        try Connection.check(sqlite3_bind_int64(statement, 1, id), operation)
                        try Connection.check(sqlite3_bind_blob(statement, 2, raw.baseAddress, Int32(raw.count), nil), operation)
                        try Connection.finish(statement, operation)
                    }
                }
            }
            if jpeg != nil, id > previewLimit { try expirePreviews() }
            // Replacing the singleton tip publishes the old row in the same commit as its last confirmation.
            try connection.statement("UPDATE clancy_archive SET open_reading_id = ?1 WHERE singleton = 1", operation) { statement in
                try Connection.check(sqlite3_bind_int64(statement, 1, id), operation)
                try Connection.finish(statement, operation)
            }
            return id
        }
        tail = (episode, id, image == nil ? normalized : nil)
        return id
    }

    func preview(id: Int64) throws -> Data? {
        let operation = "Reading window image"
        return try connection.statement("SELECT jpeg FROM previews WHERE reading_id = ?1", operation) { statement in
            try Connection.check(sqlite3_bind_int64(statement, 1, id), operation)
            guard try Connection.next(statement, operation), let bytes = sqlite3_column_blob(statement, 0) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        }
    }

    private func expirePreviews() throws {
        let operation = "Expiring old window images"
        let cutoff = try connection.statement("""
            SELECT reading_id FROM previews ORDER BY reading_id DESC LIMIT 1 OFFSET ?1
            """, operation) { statement -> Int64? in
            try Connection.check(sqlite3_bind_int64(statement, 1, previewLimit), operation)
            guard try Connection.next(statement, operation) else { return nil }
            return sqlite3_column_int64(statement, 0)
        }
        guard let cutoff else { return }
        // Image-only entries are no longer useful without their image.
        for sql in [
            "DELETE FROM readings WHERE id IN (SELECT reading_id FROM previews WHERE reading_id <= ?1) AND text = ''",
            "DELETE FROM previews WHERE reading_id <= ?1",
        ] {
            try connection.statement(sql, operation) { statement in
                try Connection.check(sqlite3_bind_int64(statement, 1, cutoff), operation)
                try Connection.finish(statement, operation)
            }
        }
    }

    func confirm(id: Int64, at: Date) throws {
        _ = try updateConfirmation(id: id, at: at)
    }

    func finish(id: Int64, at: Date?) throws {
        let operation = "Finalizing history"
        try connection.transaction {
            if let at { _ = try updateConfirmation(id: id, at: at) }
            try connection.statement("""
                UPDATE clancy_archive SET open_reading_id = NULL WHERE singleton = 1 AND open_reading_id = ?1
                """, operation) { statement in
                try Connection.check(sqlite3_bind_int64(statement, 1, id), operation)
                try Connection.finish(statement, operation)
            }
        }
        if tail?.id == id { tail = nil }
    }

    private func updateConfirmation(id: Int64, at: Date) throws -> Bool {
        let operation = "Confirming history"
        return try connection.statement("""
            UPDATE readings SET last_seen = max(last_seen, ?1)
            WHERE id = ?2 AND id = (SELECT open_reading_id FROM clancy_archive WHERE singleton = 1)
            """, operation) { statement in
            try Connection.check(sqlite3_bind_double(statement, 1, at.timeIntervalSince1970), operation)
            try Connection.check(sqlite3_bind_int64(statement, 2, id), operation)
            try Connection.finish(statement, operation)
            return sqlite3_changes(connection.handle) != 0
        }
    }

    func recent(query: String, limit: Int = 100) throws -> [Reading] {
        let count = min(limit, 500)
        guard count > 0 else { return [] }

        let match = Self.matchExpression(query)
        if match.isEmpty, !query.unicodeScalars.allSatisfy({ $0.properties.isWhitespace || $0.value == 0 }) {
            return []
        }
        let sql = match.isEmpty ? """
            SELECT r.id, r.app_name, r.bundle_id, r.text, r.first_seen, r.last_seen
            FROM readings AS r
            ORDER BY r.last_seen DESC, r.id DESC LIMIT ?1
            """ : """
            SELECT r.id, r.app_name, r.bundle_id, r.text, r.first_seen, r.last_seen
            FROM readings_fts JOIN readings AS r ON r.id = readings_fts.rowid
            WHERE readings_fts MATCH ?2
            ORDER BY r.last_seen DESC, r.id DESC LIMIT ?1
            """
        let operation = "Reading history"
        return try connection.statement(sql, operation) { statement in
            try Connection.check(sqlite3_bind_int64(statement, 1, Int64(count)), operation)
            if !match.isEmpty {
                try Connection.bind(match, to: 2, in: statement, operation)
            }
            var readings: [Reading] = []
            while try Connection.next(statement, operation) {
                readings.append(Reading(
                    id: sqlite3_column_int64(statement, 0),
                    appName: try Connection.text(statement, 1, operation),
                    bundleID: try Connection.text(statement, 2, operation),
                    text: try Connection.text(statement, 3, operation),
                    firstSeen: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
                    lastSeen: Date(timeIntervalSince1970: sqlite3_column_double(statement, 5))
                ))
            }
            return readings
        }
    }

    func delete(id: Int64) throws {
        let operation = "Deleting history"
        try connection.statement("DELETE FROM readings WHERE id = ?1", operation) { statement in
            try Connection.check(sqlite3_bind_int64(statement, 1, id), operation)
            try Connection.finish(statement, operation)
        }
        if tail?.id == id { tail = nil }
    }

    func sizeOnDisk() -> Int64 {
        let path = url.path
        var total: Int64 = 0
        for suffix in ["", "-wal", "-shm"] {
            var info = stat()
            if lstat(path + suffix, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) {
                let (sum, overflow) = total.addingReportingOverflow(info.st_size)
                total = overflow ? .max : sum
            }
        }
        return total
    }

    private static func normalized(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                pendingSpace = !result.isEmpty
            } else {
                if pendingSpace {
                    result.append(" ")
                    pendingSpace = false
                }
                result.append(scalar)
            }
        }
        return String(result)
    }

    private static func matchExpression(_ query: String) -> String {
        // FTS5 implicitly ANDs adjacent quoted terms. Only user quotes can group a phrase.
        var match = String.UnicodeScalarView()
        var inPhrase = false
        var inLiteral = false
        var pendingSpace = false

        func closeLiteral() {
            if inLiteral {
                match.append("\"")
                inLiteral = false
            }
            pendingSpace = false
        }

        for scalar in query.unicodeScalars {
            if scalar == "\"" {
                closeLiteral()
                inPhrase.toggle()
            } else if scalar.properties.isWhitespace || scalar.value == 0 {
                if inPhrase { pendingSpace = inLiteral } else { closeLiteral() }
            } else {
                if !inLiteral {
                    if !match.isEmpty { match.append(" ") }
                    match.append("\"")
                    inLiteral = true
                }
                if pendingSpace {
                    match.append(" ")
                    pendingSpace = false
                }
                match.append(scalar)
            }
        }
        closeLiteral()
        return String(match)
    }

    private static func prepareDirectory(_ url: URL) throws {
        let path = url.path
        let operation = "Preparing history directory"
        var info = stat()
        if fstatat(AT_FDCWD, path, &info, 0) == 0 {
            guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
                throw HistoryStoreError.storage(operation: operation, code: ENOTDIR)
            }
            return
        }
        let code = errno
        let parent = url.deletingLastPathComponent()
        guard code == ENOENT, parent.path != path else {
            throw HistoryStoreError.storage(operation: operation, code: code)
        }
        try prepareDirectory(parent)
        if mkdir(path, 0o700) != 0 {
            let code = errno
            guard code == EEXIST else {
                throw HistoryStoreError.storage(operation: operation, code: code)
            }
            guard fstatat(AT_FDCWD, path, &info, 0) == 0 else {
                throw HistoryStoreError.storage(operation: operation, code: errno)
            }
            guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
                throw HistoryStoreError.storage(operation: operation, code: ENOTDIR)
            }
        }
    }

    private static func prepareFiles(at path: String) throws {
        let operation = "Preparing history file"
        if try !secureFile(at: path) {
            let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            if descriptor >= 0 {
                _ = Darwin.close(descriptor)
            } else {
                let code = errno
                guard code == EEXIST, try secureFile(at: path) else {
                    throw HistoryStoreError.storage(operation: operation, code: code)
                }
            }
        }
        // SQLite inherits the main file's permissions when creating its companions.
        for suffix in ["-wal", "-shm", "-journal"] {
            _ = try secureFile(at: path + suffix)
        }
    }

    private static func secureFile(at path: String) throws -> Bool {
        let operation = "Securing history file"
        var info = stat()
        if lstat(path, &info) != 0 {
            let code = errno
            if code == ENOENT { return false }
            throw HistoryStoreError.storage(operation: operation, code: code)
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw HistoryStoreError.invalidLocation
        }
        if (info.st_mode & 0o7777) != 0o600, fchmodat(AT_FDCWD, path, 0o600, AT_SYMLINK_NOFOLLOW) != 0 {
            throw HistoryStoreError.storage(operation: operation, code: errno)
        }
        return true
    }
}

// The actor never shares this connection. Owning the handle here also closes it if setup fails.
private final class Connection {
    let handle: OpaquePointer

    init(path: String) throws {
        var opened: OpaquePointer?
        let result = sqlite3_open_v2(path, &opened, SQLITE_OPEN_READWRITE, nil)
        guard result == SQLITE_OK, let opened else {
            if let opened { sqlite3_close(opened) }
            throw HistoryStoreError.database(operation: "Opening history", code: result)
        }
        handle = opened
    }

    func configure(recoverInterruptedObservation: Bool) throws {
        try Self.check(sqlite3_busy_timeout(handle, 5_000), "Setting history busy timeout")
        let operation = "Enabling history journal"
        let wal = try statement("PRAGMA journal_mode = WAL", operation) { statement in
            guard try Self.next(statement, operation) else { return false }
            let mode = try Self.text(statement, 0, operation)
            try Self.finish(statement, operation)
            return mode == "wal"
        }
        guard wal else { throw HistoryStoreError.walUnavailable }
        try execute("""
            PRAGMA synchronous = FULL;
            PRAGMA fullfsync = ON;
            PRAGMA temp_store = MEMORY;
            PRAGMA foreign_keys = ON;
            """, "Configuring history")
        try transaction {
            try execute("""
                CREATE TABLE IF NOT EXISTS readings (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    app_name TEXT NOT NULL,
                    bundle_id TEXT NOT NULL,
                    text TEXT NOT NULL,
                    first_seen REAL NOT NULL,
                    last_seen REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS previews (
                    reading_id INTEGER PRIMARY KEY REFERENCES readings(id) ON DELETE CASCADE,
                    jpeg BLOB NOT NULL
                );
                CREATE INDEX IF NOT EXISTS readings_recent ON readings(last_seen DESC, id DESC);
                CREATE VIRTUAL TABLE IF NOT EXISTS readings_fts USING fts5(
                    text, content='readings', content_rowid='id', tokenize='unicode61'
                );
                CREATE TRIGGER IF NOT EXISTS readings_insert AFTER INSERT ON readings BEGIN
                    INSERT INTO readings_fts(rowid, text) VALUES (new.id, new.text);
                END;
                CREATE TRIGGER IF NOT EXISTS readings_delete AFTER DELETE ON readings BEGIN
                    INSERT INTO readings_fts(readings_fts, rowid, text) VALUES ('delete', old.id, old.text);
                END;
                CREATE TABLE IF NOT EXISTS clancy_archive (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    archive_id TEXT NOT NULL,
                    open_reading_id INTEGER REFERENCES readings(id) ON DELETE SET NULL
                );
                INSERT INTO clancy_archive (singleton, archive_id)
                    SELECT 1, lower(hex(randomblob(16))) WHERE NOT EXISTS (SELECT 1 FROM clancy_archive);
                CREATE VIEW IF NOT EXISTS clancy_archive_v1 AS
                    SELECT archive_id FROM clancy_archive;
                CREATE VIEW IF NOT EXISTS clancy_export_v1 AS
                    SELECT a.archive_id, r.id, r.app_name, r.bundle_id, r.text, r.first_seen, r.last_seen
                    FROM clancy_archive AS a CROSS JOIN readings AS r
                    WHERE a.singleton = 1 AND r.id IS NOT a.open_reading_id AND r.text <> '';
                """, "Initializing history")
            // Only the collector opts in on startup. Other connections must not publish a live tip.
            if recoverInterruptedObservation {
                try execute("""
                    UPDATE clancy_archive SET open_reading_id = NULL
                    WHERE singleton = 1 AND open_reading_id IS NOT NULL
                    """, "Recovering interrupted history")
            }
        }
    }

    deinit {
        sqlite3_close(handle)
    }

    func transaction<T>(_ work: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE", "Starting history transaction")
        do {
            let result = try work()
            try execute("COMMIT", "Committing history")
            return result
        } catch {
            try? execute("ROLLBACK", "Rolling back history")
            throw error
        }
    }

    func statement<T>(_ sql: String, _ operation: String, _ work: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        try Self.check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil), operation)
        guard let statement else { throw HistoryStoreError.database(operation: operation, code: SQLITE_MISUSE) }
        defer { sqlite3_finalize(statement) }
        return try work(statement)
    }

    static func bind(_ value: String, to index: Int32, in statement: OpaquePointer, _ operation: String) throws {
        guard let count = Int32(exactly: value.utf8.count) else {
            throw HistoryStoreError.database(operation: operation, code: SQLITE_TOOBIG)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try value.withCString { bytes in
            try check(sqlite3_bind_text(statement, index, bytes, count, transient), operation)
        }
    }

    static func text(_ statement: OpaquePointer, _ index: Int32, _ operation: String) throws -> String {
        // Non-null TEXT columns and the journal-mode result use explicit byte lengths.
        guard let bytes = sqlite3_column_text(statement, index) else {
            let code = sqlite3_errcode(sqlite3_db_handle(statement))
            throw HistoryStoreError.database(operation: operation, code: code == SQLITE_NOMEM ? code : SQLITE_MISMATCH)
        }
        let count = Int(sqlite3_column_bytes(statement, index))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    static func check(_ result: Int32, _ operation: String) throws {
        if result != SQLITE_OK { throw HistoryStoreError.database(operation: operation, code: result) }
    }

    static func next(_ statement: OpaquePointer, _ operation: String) throws -> Bool {
        let result = sqlite3_step(statement)
        switch result {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw HistoryStoreError.database(operation: operation, code: result)
        }
    }

    static func finish(_ statement: OpaquePointer, _ operation: String) throws {
        let result = sqlite3_step(statement)
        if result != SQLITE_DONE { throw HistoryStoreError.database(operation: operation, code: result) }
    }

    private func execute(_ sql: String, _ operation: String) throws {
        try Self.check(sqlite3_exec(handle, sql, nil, nil, nil), operation)
    }
}
