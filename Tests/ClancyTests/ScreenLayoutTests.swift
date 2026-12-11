import CoreGraphics
import Foundation
import XCTest
@testable import Clancy

final class ScreenLayoutTests: XCTestCase {
    func testVisionBoxesBecomeWindowPointsFromTheTopLeft() {
        let layout = ScreenLayout(windowSize: CGSize(width: 1000, height: 500), observations: [
            .init(box: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04), confidence: 0.934, text: "Top line"),
            .init(box: CGRect(x: 0, y: 0, width: 1, height: 0.1), confidence: 0.2, text: "Bottom bar"),
        ])
        XCTAssertEqual(layout.w, 1000)
        XCTAssertEqual(layout.h, 500)
        XCTAssertEqual(layout.lines, [
            .init(x: 100, y: 80, w: 500, h: 20, c: 93, t: "Top line"),
            .init(x: 0, y: 450, w: 1000, h: 50, c: 20, t: "Bottom bar"),
        ])
    }

    func testStoredShapeIsTheOneActivityWatchReceives() throws {
        let layout = ScreenLayout(w: 800, h: 600, lines: [.init(x: 8, y: 40, w: 70, h: 14, c: 99, t: "Spaces")])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(layout)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["w", "h", "lines"])
        let line = try XCTUnwrap((object["lines"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(line.keys), ["x", "y", "w", "h", "c", "t"])
        XCTAssertEqual(line["t"] as? String, "Spaces")
    }
}
