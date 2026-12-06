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
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 768)
        XCTAssertEqual(decoded.height, 230)
        let beforeExpiry = try await reopened.recent(query: "")
        XCTAssertEqual(beforeExpiry.map(\.id), [noText, text])

        let textOnly = try await reopened.record(episode: episode, appName: "Editor", bundleID: "example.editor",
                                                 text: "Text-only observation", at: start.addingTimeInterval(2))
        let missingPreview = try await reopened.preview(id: textOnly)
        XCTAssertNil(missingPreview)
        let retainedPreview = try await reopened.preview(id: text)
        XCTAssertNotNil(retainedPreview, "Text-only observations must not consume a preview slot")

        let latest = try await reopened.record(episode: episode, appName: "Editor", bundleID: "example.editor",
                                               text: "New title", at: start.addingTimeInterval(3), image: frame)
        let expired = try await reopened.preview(id: text)
        XCTAssertNil(expired)
        let search = try await reopened.recent(query: "searchable")
        XCTAssertEqual(search.map(\.id), [text])

        let other = try await reopened.record(episode: episode, appName: "Editor", bundleID: "example.editor",
                                              text: "New title", at: start.addingTimeInterval(4), image: frame)
        let afterExpiry = try await reopened.recent(query: "")
        XCTAssertEqual(afterExpiry.map(\.id), [other, latest, textOnly, text])
        try await reopened.delete(id: other)
        let deleted = try await reopened.preview(id: other)
        XCTAssertNil(deleted)
    }

    func testDenseFrameFitsTheJPEGByteBudget() throws {
        let edge = 768
        var pixels = Data(count: edge * edge)
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var state: UInt32 = 1
            for i in bytes.indices {
                state ^= state << 13
                state ^= state >> 17
                state ^= state << 5
                bytes[i] = UInt8(truncatingIfNeeded: state)
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let frame = try XCTUnwrap(CGImage(width: edge, height: edge, bitsPerComponent: 8, bitsPerPixel: 8,
                                         bytesPerRow: edge, space: CGColorSpaceCreateDeviceGray(),
                                         bitmapInfo: [], provider: provider, decode: nil,
                                         shouldInterpolate: false, intent: .defaultIntent))
        let jpeg = try XCTUnwrap(FrameJPEG.encode(frame))
        XCTAssertLessThanOrEqual(jpeg.count, 48 * 1024)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertLessThan(decoded.width, edge)
        XCTAssertEqual(decoded.width, decoded.height)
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
