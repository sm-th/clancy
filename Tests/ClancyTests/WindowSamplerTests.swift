import CoreGraphics
import XCTest
@testable import Clancy

final class WindowSamplerTests: XCTestCase {
    private let bounds = CGRect(x: 80, y: 100, width: 1_000, height: 750)

    func testCaptureNeverSubstitutesAnotherWindowWithIdenticalBounds() throws {
        let first = window(591)
        let second = window(595)
        XCTAssertEqual(WindowSampler.describeFocusedWindow(id: 591, pid: 42, record: second),
                       .failure(.windowNotFound))
        XCTAssertEqual(try WindowSampler.describeFocusedWindow(id: 591, pid: 42, record: first).get().id, 591)
        XCTAssertEqual(try WindowSampler.describeFocusedWindow(id: 595, pid: 42, record: second).get().id, 595)
    }

    func testCaptureRejectsAnIDOwnedByADifferentProcess() {
        XCTAssertEqual(WindowSampler.describeFocusedWindow(id: 591, pid: 42, record: window(591, pid: 43)),
                       .failure(.windowNotFound))
    }

    func testCaptureCannotProceedWithoutAnExactVisibleWindow() {
        XCTAssertEqual(WindowSampler.describeFocusedWindow(id: kCGNullWindowID, pid: 42, record: window(591)),
                       .failure(.invalidWindowID))
        XCTAssertEqual(WindowSampler.describeFocusedWindow(id: 591, pid: 42, record: nil),
                       .failure(.windowNotFound))
        XCTAssertEqual(WindowSampler.describeFocusedWindow(id: 591, pid: 42, record: window(591, visible: false)),
                       .failure(.notVisible))
    }

    private func window(_ id: CGWindowID, pid: pid_t = 42, visible: Bool = true) -> [String: Any] {
        [
            kCGWindowNumber as String: id,
            kCGWindowOwnerPID as String: pid,
            kCGWindowBounds as String: ["X": bounds.minX, "Y": bounds.minY, "Width": bounds.width, "Height": bounds.height],
            kCGWindowIsOnscreen as String: visible,
            kCGWindowAlpha as String: CGFloat(1),
        ]
    }
}
