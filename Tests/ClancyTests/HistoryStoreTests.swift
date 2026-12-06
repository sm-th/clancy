import XCTest
@testable import Clancy

final class HistoryStoreTests: XCTestCase {
    func testTextPersistsAfterReopenAndCanBeFoundAndDeleted() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.sqlite3")
        let instant = Date(timeIntervalSince1970: 1_700_000_000)
        let text = "Build complete\n\u{0421}\u{0431}\u{043E}\u{0440}\u{043A}\u{0430}"
        let id = try await writeObservation(at: url, when: instant, text: text)

        let store = try HistoryStore(url: url)
        let english = try await store.recent(query: "build complete")
        XCTAssertEqual(english.map(\.id), [id])
        XCTAssertEqual(english.first?.text, text)
        let russian = try await store.recent(query: "\u{0441}\u{0431}\u{043E}\u{0440}\u{043A}\u{0430}")
        XCTAssertEqual(russian.map(\.id), [id])
        try await store.delete(id: id)
        let deleted = try await store.recent(query: "build")
        XCTAssertEqual(deleted.count, 0)
    }

    func testContiguousRepeatMergesButBlankAndFocusSplitObservations() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(url: directory.appendingPathComponent("history.sqlite3"))
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let first = UUID(), second = UUID()
        let a = try await store.record(episode: first, appName: "Editor", bundleID: "example.editor", text: "Read  this", at: start)
        let repeated = try await store.record(episode: first, appName: "Editor", bundleID: "example.editor", text: "Read this", at: start.addingTimeInterval(1))
        XCTAssertEqual(a, repeated)
        try await store.confirm(id: a, at: start.addingTimeInterval(5))
        let blank = try await store.record(episode: first, appName: "Editor", bundleID: "example.editor", text: " ", at: start.addingTimeInterval(6))
        XCTAssertEqual(blank, 0)
        let b = try await store.record(episode: first, appName: "Editor", bundleID: "example.editor", text: "Read this", at: start.addingTimeInterval(7))
        let c = try await store.record(episode: second, appName: "Editor", bundleID: "example.editor", text: "Read this", at: start.addingTimeInterval(8))
        let history = try await store.recent(query: "")
        XCTAssertEqual(history.map(\.id), [c, b, a])
        XCTAssertEqual(history.last?.text, "Read  this")
        XCTAssertEqual(history.last?.lastSeen, start.addingTimeInterval(5))
    }

    func testConfirmationCanAdvanceAnOlderReadingAfterReopen() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.sqlite3")
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let id = try await writeObservation(at: url, when: start, text: "Older observation")
        let newerID = try await writeObservation(at: url, when: start.addingTimeInterval(10), text: "Newer observation")

        let store = try HistoryStore(url: url)
        let confirmed = start.addingTimeInterval(15)
        try await store.confirm(id: id, at: confirmed)
        try await store.confirm(id: id, at: start.addingTimeInterval(5))
        let history = try await store.recent(query: "")
        XCTAssertEqual(history.map(\.id), [id, newerID])
        XCTAssertEqual(history.first?.firstSeen, start)
        XCTAssertEqual(history.first?.lastSeen, confirmed)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func writeObservation(at url: URL, when date: Date, text: String) async throws -> Int64 {
        let store = try HistoryStore(url: url)
        return try await store.record(episode: UUID(), appName: "Editor", bundleID: "example.editor", text: text, at: date)
    }
}
