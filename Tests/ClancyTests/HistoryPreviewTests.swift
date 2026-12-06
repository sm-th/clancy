import CoreGraphics
import ImageIO
import XCTest
@testable import Clancy

final class HistoryPreviewTests: XCTestCase {
    func testPreviewSurvivesReopenAndExpiresWithoutRemovingSearchableText() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.sqlite3")
        let episode = UUID()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let frame = try makeFrame()
        let store = try HistoryStore(url: url, previewLimit: 2)
        let text = try await store.record(episode: episode, appName: "Editor", bundleID: "example.editor",
                                          text: "Searchable title", at: start, image: frame)
        let noText = try await store.record(episode: episode, appName: "Editor", bundleID: "example.editor",
                                            text: "", at: start.addingTimeInterval(1), image: frame)
        let reopened = try HistoryStore(url: url, previewLimit: 2)
        let data = try await reopened.preview(id: text)
        let jpeg = try XCTUnwrap(data)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width, frame.width)
        let beforeExpiry = try await reopened.recent(query: "")
        XCTAssertEqual(beforeExpiry.map(\.id), [noText, text])

        let latest = try await reopened.record(episode: episode, appName: "Editor", bundleID: "example.editor",
                                               text: "New title", at: start.addingTimeInterval(2), image: frame)
        let expired = try await reopened.preview(id: text)
        XCTAssertNil(expired)
        let search = try await reopened.recent(query: "searchable")
        XCTAssertEqual(search.map(\.id), [text])

        let other = try await reopened.record(episode: episode, appName: "Editor", bundleID: "example.editor",
                                              text: "New title", at: start.addingTimeInterval(3), image: frame)
        let afterExpiry = try await reopened.recent(query: "")
        XCTAssertEqual(afterExpiry.map(\.id), [other, latest, text])
        try await reopened.delete(id: other)
        let deleted = try await reopened.preview(id: other)
        XCTAssertNil(deleted)
    }

    private func makeFrame() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1000, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1000, height: 300))
        context.setFillColor(CGColor(gray: 0.4, alpha: 1))
        context.fill(CGRect(x: 50, y: 50, width: 200, height: 40))
        return try XCTUnwrap(context.makeImage())
    }
}
