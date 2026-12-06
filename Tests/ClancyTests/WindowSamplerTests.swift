import CoreGraphics
import XCTest
@testable import Clancy

final class WindowSamplerTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 33, width: 1470, height: 857)
    private let chrome = "com.google.Chrome"

    func testChromeFindsItsWindowDespiteTheAccessibilityTitleSuffix() throws {
        for (axTitle, cgTitle) in [
            ("Example Domain - Google Chrome \u{2013} Work", "Example Domain"),
            ("Example Domain - Google Chrome - Work", "Example Domain - Google Chrome"),
            ("Example Domain - Google Chrome", "Example Domain"),
        ] {
            let result = WindowSampler.matchFocusedWindow(pid: 42, bundleID: chrome, bounds: bounds,
                                                          title: axTitle, windows: [window(101, title: cgTitle)])
            XCTAssertEqual(try result.get().id, 101, axTitle)
        }
    }

    func testChromeDoesNotAcceptDifferentPagesOrUnrecognizedTitleSuffixes() {
        let windows = [window(101, title: "Example Domain")]
        for title in ["Another Page - Google Chrome - Work", "Example Domain - Google Chrome settings"] {
            XCTAssertEqual(WindowSampler.matchFocusedWindow(pid: 42, bundleID: chrome, bounds: bounds,
                                                            title: title, windows: windows), .failure(.titleMismatch))
        }
    }

    func testChromeDoesNotChooseBetweenMatchingOverlappingWindows() {
        let windows = [window(101, title: "Example Domain"), window(102, title: "Example Domain", visible: false)]
        let result = WindowSampler.matchFocusedWindow(pid: 42, bundleID: chrome, bounds: bounds,
                                                      title: "Example Domain - Google Chrome - Work", windows: windows)
        XCTAssertEqual(result, .failure(.ambiguous))
    }

    func testChromeChoosesTheExactTitleOverAnOverlappingSuffixMatch() throws {
        let title = "Example Domain - Google Chrome"
        let exact = window(101, title: title)
        let suffixMatch = window(102, title: "Example Domain")
        for windows in [[exact, suffixMatch], [suffixMatch, exact]] {
            let result = WindowSampler.matchFocusedWindow(pid: 42, bundleID: chrome, bounds: bounds,
                                                          title: title, windows: windows)
            XCTAssertEqual(try result.get().id, 101)
        }
    }

    func testChromeDoesNotUseASuffixMatchWhenAnotherWindowSharesTheBounds() {
        let suffixMatch = window(101, title: "Example Domain")
        for otherVisible in [true, false] {
            let other = window(102, title: "Another Page", visible: otherVisible)
            for windows in [[other, suffixMatch], [suffixMatch, other]] {
                let result = WindowSampler.matchFocusedWindow(pid: 42, bundleID: chrome, bounds: bounds,
                                                              title: "Example Domain - Google Chrome", windows: windows)
                XCTAssertEqual(result, .failure(.ambiguous))
            }
        }
    }

    func testChromeDoesNotReplaceAnOffscreenExactMatchWithAnOnscreenSuffixMatch() {
        let title = "Example Domain - Google Chrome"
        let windows = [window(101, title: "Example Domain"), window(102, title: title, visible: false)]
        let result = WindowSampler.matchFocusedWindow(pid: 42, bundleID: chrome, bounds: bounds,
                                                      title: title, windows: windows)
        XCTAssertEqual(result, .failure(.notVisible))
    }

    func testMatchingTitlesDoNotOverrideProcessBoundsOrVisibility() {
        let title = "Example Domain"
        let otherWindows = [window(101, title: title, pid: 43),
                            window(102, title: title, frame: bounds.offsetBy(dx: 2, dy: 0))]
        XCTAssertEqual(WindowSampler.matchFocusedWindow(pid: 42, bundleID: chrome, bounds: bounds,
                                                        title: title, windows: otherWindows), .failure(.noMatchingBounds))
        XCTAssertEqual(WindowSampler.matchFocusedWindow(pid: 42, bundleID: chrome, bounds: bounds,
                                                        title: title, windows: [window(103, title: title, visible: false)]),
                       .failure(.notVisible))
    }

    func testOtherAppsStillRequireMatchingTitlesWhenBothAreAvailable() throws {
        let windows = [window(101, title: "Example Domain")]
        let result = WindowSampler.matchFocusedWindow(pid: 42, bundleID: "com.apple.Safari", bounds: bounds,
                                                      title: "Example Domain - Google Chrome", windows: windows)
        XCTAssertEqual(result, .failure(.titleMismatch))
        let exact = WindowSampler.matchFocusedWindow(pid: 42, bundleID: "com.apple.Safari", bounds: bounds,
                                                     title: "Example Domain", windows: windows)
        XCTAssertEqual(try exact.get().id, 101)
    }

    private func window(_ id: CGWindowID, title: String, visible: Bool = true, pid: pid_t = 42,
                        frame: CGRect? = nil) -> [String: Any] {
        let rect = frame ?? bounds
        return [
            kCGWindowNumber as String: id,
            kCGWindowOwnerPID as String: pid,
            kCGWindowBounds as String: ["X": rect.minX, "Y": rect.minY, "Width": rect.width, "Height": rect.height],
            kCGWindowName as String: title,
            kCGWindowIsOnscreen as String: visible,
            kCGWindowAlpha as String: CGFloat(1),
        ]
    }
}
