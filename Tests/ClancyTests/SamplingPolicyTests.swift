import XCTest
@testable import Clancy

final class SamplingPolicyTests: XCTestCase {
    func testNewWindowWaitsEvenBeforeAnyCapture() {
        let policy = SamplingPolicy()
        XCTAssertEqual(policy.nextCaptureAt(windowSeenAt: 10, timing: .init()), 11)
        XCTAssertEqual(policy.nextCaptureAt(windowSeenAt: 10, timing: .init(focusDelay: 5, interval: 1)), 15)
    }

    func testIntervalAppliesAcrossWindowsEvenWhenFocusDelayIsShorter() {
        var policy = SamplingPolicy()
        policy.didFinishCapture(at: 12)
        let timing = SamplingPolicy.Timing(focusDelay: 0.5, interval: 3)
        XCTAssertEqual(policy.nextCaptureAt(windowSeenAt: 10, timing: timing), 15)
        XCTAssertEqual(policy.nextCaptureAt(windowSeenAt: 12.5, timing: timing), 15)
    }

    func testSwitchingRestartsTheFocusWaitEvenWhenCaptureIsDue() {
        var policy = SamplingPolicy()
        policy.didFinishCapture(at: 12)
        let timing = SamplingPolicy.Timing(focusDelay: 5, interval: 1)
        XCTAssertEqual(policy.nextCaptureAt(windowSeenAt: 6, timing: timing), 13)
        XCTAssertEqual(policy.nextCaptureAt(windowSeenAt: 14, timing: timing), 19)
    }

    func testChangingTheSettingsDoesNotResetTheLastCapture() {
        var policy = SamplingPolicy()
        policy.didFinishCapture(at: 12)
        XCTAssertEqual(policy.nextCaptureAt(windowSeenAt: 10, timing: .init()), 13)
        XCTAssertEqual(policy.nextCaptureAt(windowSeenAt: 10, timing: .init(focusDelay: 1, interval: 5)), 17)
        XCTAssertEqual(policy.nextCaptureAt(windowSeenAt: 10, timing: .init(focusDelay: 1, interval: 0)), 13)
    }
}
