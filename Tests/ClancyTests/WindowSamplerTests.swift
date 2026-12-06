import CoreGraphics
import XCTest
@testable import Clancy

final class WindowSamplerTests: XCTestCase {
    func testOtherAppCannotWinEvenWithTheSameTitleAndBounds() {
        let passwordManager = window(590, pid: 43, title: "Google Chrome")
        let chrome = window(591, title: "Google Chrome")
        XCTAssertEqual(WindowSampler.firstWindow(ownedBy: 42, in: [passwordManager, chrome])?.id, 591)
        XCTAssertNil(WindowSampler.firstWindow(ownedBy: 42, in: [passwordManager]))
    }

    func testReorderingIdenticalChromeWindowsChangesWhichIDIsEligible() {
        let first = window(591)
        let second = window(595)
        let target = CaptureTarget(pid: 42, windowID: 591, bundleID: "com.google.Chrome", appName: "Chrome")
        XCTAssertEqual(WindowSampler.firstWindow(ownedBy: 42, in: [first, second])?.id, 591)
        XCTAssertEqual(WindowSampler.firstWindow(ownedBy: 42, in: [second, first])?.id, 595)
        XCTAssertFalse(target.matchesSource(id: 595, pid: 42, bundleID: "com.google.Chrome"))
    }

    func testFloatingAndOffscreenWindowsAreNotCaptured() {
        let pip = window(590, layer: Int(CGWindowLevelForKey(.floatingWindow)))
        let offscreen = window(591, visible: false)
        let browser = window(595)
        XCTAssertEqual(WindowSampler.firstWindow(ownedBy: 42, in: [pip, offscreen, browser])?.id, 595)
        XCTAssertNil(WindowSampler.firstWindow(ownedBy: 42, in: [pip, offscreen]))
    }

    func testScreenCaptureKitSourceMustBelongToTheSelectedAppEvenWithTheSameID() {
        let target = CaptureTarget(pid: 42, windowID: 591, bundleID: "com.google.Chrome", appName: "Chrome")
        XCTAssertFalse(target.matchesSource(id: 591, pid: 43, bundleID: "com.1password.1password"))
        XCTAssertFalse(target.matchesSource(id: 591, pid: 42, bundleID: "com.1password.1password"))
        XCTAssertFalse(target.matchesSource(id: 591, pid: 43, bundleID: "com.google.Chrome"))
        XCTAssertTrue(target.matchesSource(id: 591, pid: 42, bundleID: "com.google.Chrome"))
    }

    func testPasswordManagersRemainExcludedWithNoCustomExclusions() {
        XCTAssertTrue(WindowSampler.isExcluded("com.1password.1password", in: []))
        XCTAssertTrue(WindowSampler.isExcluded("com.agilebits.onepassword7", in: []))
        XCTAssertTrue(WindowSampler.isExcluded("com.google.Chrome", in: ["com.google.Chrome"]))
        XCTAssertFalse(WindowSampler.isExcluded("com.google.Chrome", in: []))
    }

    private func window(_ id: CGWindowID, pid: pid_t = 42, title: String = "Same title", visible: Bool = true,
                        layer: Int = Int(CGWindowLevelForKey(.normalWindow))) -> [String: Any] {
        [
            kCGWindowNumber as String: id,
            kCGWindowOwnerPID as String: pid,
            kCGWindowName as String: title,
            kCGWindowLayer as String: layer,
            kCGWindowBounds as String: ["X": 80, "Y": 100, "Width": 1_000, "Height": 750],
            kCGWindowIsOnscreen as String: visible,
            kCGWindowAlpha as String: CGFloat(1),
        ]
    }
}
