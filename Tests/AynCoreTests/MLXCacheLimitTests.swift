import XCTest

@testable import AynCore

final class MLXCacheLimitTests: XCTestCase {
    private let megabyte = 1024 * 1024

    func testDefaultsToSixtyFourMegabytesWithNoOverride() {
        XCTAssertEqual(MLXCacheLimit.bytes(megabytes: nil), 64 * megabyte)
    }

    func testAnOverrideIsReadAsMegabytes() {
        XCTAssertEqual(MLXCacheLimit.bytes(megabytes: "256"), 256 * megabyte)
    }

    func testZeroIsAnOverrideAndNotAnAbsentOne() {
        // 2 MB and 64 MB translated the same sentence in the same time, so
        // asking for no pool at all is a measurement worth being able to make.
        XCTAssertEqual(MLXCacheLimit.bytes(megabytes: "0"), 0)
    }

    func testANegativeOverrideFallsBackToTheDefault() {
        XCTAssertEqual(MLXCacheLimit.bytes(megabytes: "-1"), 64 * megabyte)
    }

    func testTextThatIsNotANumberFallsBackToTheDefault() {
        XCTAssertEqual(MLXCacheLimit.bytes(megabytes: "lots"), 64 * megabyte)
        XCTAssertEqual(MLXCacheLimit.bytes(megabytes: ""), 64 * megabyte)
        XCTAssertEqual(MLXCacheLimit.bytes(megabytes: "64MB"), 64 * megabyte)
    }

    func testAnOverrideTooLargeToBeBytesFallsBackToTheDefault() {
        // A debug knob must not be able to kill the app it exists to measure:
        // multiplying out to more than `Int.max` bytes traps at runtime, and
        // this one is read at startup, so the crash would be the launch.
        XCTAssertEqual(MLXCacheLimit.bytes(megabytes: "99999999999999"), 64 * megabyte)
        XCTAssertEqual(MLXCacheLimit.bytes(megabytes: "\(Int.max)"), 64 * megabyte)
    }
}
