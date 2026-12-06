import XCTest
@testable import Clancy

final class CaptureHealthTests: XCTestCase {
    private let chrome = CaptureHealth.Issue(reason: "No focused window ID", bundleID: "com.google.Chrome")

    func testPersistentFailureWarnsOnceUntilCaptureRecovers() {
        var health = CaptureHealth()
        XCTAssertFalse(health.report(chrome, at: 10))
        XCTAssertFalse(health.report(chrome, at: 14.9))
        XCTAssertTrue(health.report(chrome, at: 15))
        XCTAssertEqual(health.active, chrome)
        XCTAssertFalse(health.report(chrome, at: 65))

        health.interrupt()
        health.recovered(bundleID: "com.apple.Safari")
        XCTAssertEqual(health.active, chrome, "Switching to an app that works must not hide the Chrome failure")
        health.recovered(bundleID: "com.google.Chrome")
        XCTAssertNil(health.active)
        XCTAssertFalse(health.report(chrome, at: 70))
        XCTAssertTrue(health.report(chrome, at: 75))
    }

    func testUnrelatedFailuresDoNotAddUpToAWarning() {
        var health = CaptureHealth()
        let safari = CaptureHealth.Issue(reason: "No frame", bundleID: "com.apple.Safari")
        XCTAssertFalse(health.report(chrome, at: 0))
        XCTAssertFalse(health.report(safari, at: 4))
        XCTAssertFalse(health.report(chrome, at: 8))
        health.interrupt()
        XCTAssertFalse(health.report(chrome, at: 20))
        XCTAssertNil(health.active)
    }

    func testPausingClearsAnActiveWarningAndDoesNotCountPausedTime() {
        var health = CaptureHealth()
        XCTAssertFalse(health.report(chrome, at: 0))
        XCTAssertTrue(health.report(chrome, at: 6))
        health.pause()
        XCTAssertNil(health.active)
        XCTAssertFalse(health.report(chrome, at: 60))
    }
}
