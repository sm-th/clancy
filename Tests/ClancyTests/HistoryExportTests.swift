import SQLite3
import XCTest
@testable import Clancy

final class HistoryExportTests: XCTestCase {
    func testLegacyArchiveExportsTextWithoutLosingHistoryOrPreviews() async throws {
        let url = try temporaryArchiveURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]))
        try withDatabase(url, flags: SQLITE_OPEN_READWRITE) { db in
            XCTAssertEqual(sqlite3_exec(db, """
                CREATE TABLE readings (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    app_name TEXT NOT NULL,
                    bundle_id TEXT NOT NULL,
                    text TEXT NOT NULL,
                    first_seen REAL NOT NULL,
                    last_seen REAL NOT NULL
                );
                CREATE TABLE previews (
                    reading_id INTEGER PRIMARY KEY REFERENCES readings(id) ON DELETE CASCADE,
                    jpeg BLOB NOT NULL
                );
                CREATE VIRTUAL TABLE readings_fts USING fts5(
                    text, content='readings', content_rowid='id', tokenize='unicode61'
                );
                CREATE TRIGGER readings_insert AFTER INSERT ON readings BEGIN
                    INSERT INTO readings_fts(rowid, text) VALUES (new.id, new.text);
                END;
                INSERT INTO readings VALUES
                    (7, 'Editor', 'example.editor', 'Legacy OCR', 1700000000.25, 1700000002.5),
                    (8, 'Editor', 'example.editor', '', 1700000003.0, 1700000003.0);
                INSERT INTO previews VALUES (8, X'FFD8FFD9');
                """, nil, nil, nil), SQLITE_OK)
        }

        let store = try HistoryStore(url: url)
        let snapshot = try readExport(url)
        XCTAssertFalse(snapshot.archiveID.isEmpty)
        XCTAssertEqual(snapshot.rows, [ExportRow(archiveID: snapshot.archiveID, id: 7, appName: "Editor",
            bundleID: "example.editor", text: "Legacy OCR", firstSeen: 1_700_000_000.25, lastSeen: 1_700_000_002.5)])
        let search = try await store.recent(query: "legacy")
        XCTAssertEqual(search.map(\.id), [7])
        let preview = try await store.preview(id: 8)
        XCTAssertEqual(preview, Data([0xff, 0xd8, 0xff, 0xd9]))
        let newID = try await store.record(episode: UUID(), appName: "Editor", bundleID: "example.editor",
                                          text: "New OCR", at: instant(4))
        XCTAssertGreaterThan(newID, 8)
        XCTAssertEqual(try readExport(url).archiveID, snapshot.archiveID)
    }

    func testRolloverAndFinishPublishOnlyFrozenObservationsInIDOrder() async throws {
        let url = try temporaryArchiveURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try HistoryStore(url: url)
        let empty = try readExport(url)
        XCTAssertFalse(empty.archiveID.isEmpty)
        XCTAssertTrue(empty.rows.isEmpty)
        let episode = UUID()
        let first = try await store.record(episode: episode, appName: "Editor", bundleID: "example.editor",
                                          text: "First  text", at: instant(0))
        let otherConnection = try HistoryStore(url: url)
        let recent = try await otherConnection.recent(query: "")
        XCTAssertEqual(recent.map(\.id), [first])
        XCTAssertTrue(try readExport(url).rows.isEmpty)
        let repeated = try await store.record(episode: episode, appName: "Editor", bundleID: "example.editor",
                                             text: "First text", at: instant(2))
        XCTAssertEqual(repeated, first)
        XCTAssertTrue(try readExport(url).rows.isEmpty)

        let second = try await store.record(episode: episode, appName: "Editor", bundleID: "example.editor",
                                            text: "Changed text", at: instant(5), previousLastConfirmed: instant(4))
        let rolled = try readExport(url).rows
        XCTAssertEqual(rolled.map(\.id), [first])
        XCTAssertEqual(rolled.first?.text, "First  text")
        XCTAssertEqual(rolled.first?.lastSeen, instant(4).timeIntervalSince1970)
        try await store.confirm(id: first, at: instant(10))
        try await store.finish(id: second, at: instant(7))
        let finished = try readExport(url).rows
        XCTAssertEqual(finished.map(\.id), [first, second])
        XCTAssertEqual(finished.map(\.lastSeen), [instant(4).timeIntervalSince1970, instant(7).timeIntervalSince1970])
    }

    func testRecoveryPublishesInterruptedObservationAtItsLastPersistedTime() async throws {
        let url = try temporaryArchiveURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let interrupted = try HistoryStore(url: url)
        let archiveID = try readExport(url).archiveID
        let row = try await interrupted.record(episode: UUID(), appName: "Editor", bundleID: "example.editor",
                                               text: "Before stop", at: instant(0))
        try await interrupted.confirm(id: row, at: instant(2))
        XCTAssertTrue(try readExport(url).rows.isEmpty)
        let restarted = try HistoryStore(url: url, recoverInterruptedObservation: true)
        let afterRecovery = try readExport(url)
        XCTAssertEqual(afterRecovery.archiveID, archiveID)
        XCTAssertEqual(afterRecovery.rows.map(\.id), [row])
        XCTAssertEqual(afterRecovery.rows.first?.lastSeen, instant(2).timeIntervalSince1970)
        let after = try await restarted.record(episode: UUID(), appName: "Editor", bundleID: "example.editor",
                                             text: "After restart", at: instant(8))
        let blank = try await restarted.record(episode: UUID(), appName: "Editor", bundleID: "example.editor",
                                             text: " \n", at: instant(10), previousLastConfirmed: instant(9))
        XCTAssertEqual(blank, 0)
        let afterBlank = try readExport(url).rows
        XCTAssertEqual(afterBlank.map(\.id), [row, after])
        XCTAssertEqual(afterBlank.last?.lastSeen, instant(9).timeIntervalSince1970)
    }

    private struct ExportRow: Equatable {
        let archiveID: String
        let id: Int64
        let appName: String
        let bundleID: String
        let text: String
        let firstSeen: Double
        let lastSeen: Double
    }

    private func readExport(_ url: URL) throws -> (archiveID: String, rows: [ExportRow]) {
        try withDatabase(url, flags: SQLITE_OPEN_READONLY) { db in
            let archiveID = try query(db, "SELECT archive_id FROM clancy_archive_v1") { statement in
                XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
                let id = try text(statement, 0)
                XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
                return id
            }
            let rows = try query(db, """
                SELECT archive_id, id, app_name, bundle_id, text, first_seen, last_seen
                FROM clancy_export_v1 ORDER BY id
                """) { statement in
                var rows: [ExportRow] = []
                var result = sqlite3_step(statement)
                while result == SQLITE_ROW {
                    rows.append(ExportRow(archiveID: try text(statement, 0), id: sqlite3_column_int64(statement, 1),
                        appName: try text(statement, 2), bundleID: try text(statement, 3), text: try text(statement, 4),
                        firstSeen: sqlite3_column_double(statement, 5), lastSeen: sqlite3_column_double(statement, 6)))
                    result = sqlite3_step(statement)
                }
                XCTAssertEqual(result, SQLITE_DONE)
                return rows
            }
            return (archiveID, rows)
        }
    }

    private func withDatabase<T>(_ url: URL, flags: Int32, _ use: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &db, flags, nil)
        defer { if let db { sqlite3_close(db) } }
        XCTAssertEqual(result, SQLITE_OK)
        return try use(XCTUnwrap(db))
    }

    private func query<T>(_ db: OpaquePointer, _ sql: String, _ read: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        let prepared = try XCTUnwrap(statement)
        defer { sqlite3_finalize(prepared) }
        return try read(prepared)
    }

    private func text(_ statement: OpaquePointer, _ column: Int32) throws -> String {
        let bytes = try XCTUnwrap(sqlite3_column_text(statement, column))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))),
                      as: UTF8.self)
    }

    private func temporaryArchiveURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory.appendingPathComponent("history.sqlite3")
    }

    private func instant(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_700_000_000 + seconds) }
}
