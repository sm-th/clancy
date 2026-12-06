import XCTest
@testable import Clancy

final class SamplingPolicyTests: XCTestCase {
    func testStableContentDoesNotRunOCRRepeatedly() {
        var policy = SamplingPolicy()
        XCTAssertEqual(policy.observe(at: 0, moved: false, differsFromOCR: true, lowPower: false), .recognize)
        policy.didRecognize(at: 0)
        XCTAssertEqual(policy.observe(at: 1, moved: false, differsFromOCR: false, lowPower: false), .confirm)
        XCTAssertEqual(policy.observe(at: 90, moved: false, differsFromOCR: false, lowPower: false), .confirm)
    }

    func testContinuousScrollingHasADeadlineThenCapturesFinalPage() {
        var policy = SamplingPolicy()
        policy.didRecognize(at: 0)
        for time in [0.25, 0.5, 0.8, 1.2, 1.6] {
            XCTAssertEqual(policy.observe(at: time, moved: true, differsFromOCR: true, lowPower: false), .wait)
        }
        XCTAssertEqual(policy.observe(at: 1.75, moved: true, differsFromOCR: true, lowPower: false), .recognize)
        policy.didRecognize(at: 1.75)
        XCTAssertEqual(policy.observe(at: 2.1, moved: true, differsFromOCR: true, lowPower: false), .wait)
        XCTAssertEqual(policy.observe(at: 2.6, moved: false, differsFromOCR: true, lowPower: false), .recognize)
    }

    func testLowPowerDefersTheNextOCRWithoutDroppingIt() {
        var policy = SamplingPolicy()
        policy.didRecognize(at: 0)
        XCTAssertEqual(policy.observe(at: 0.5, moved: true, differsFromOCR: true, lowPower: true), .wait)
        XCTAssertEqual(policy.observe(at: 1.25, moved: false, differsFromOCR: true, lowPower: true), .wait)
        XCTAssertEqual(policy.observe(at: 1.5, moved: false, differsFromOCR: true, lowPower: true), .recognize)
    }
}
