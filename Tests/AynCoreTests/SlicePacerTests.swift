import XCTest

@testable import AynCore

final class SlicePacerTests: XCTestCase {
    private let pacer = SlicePacer(sliceSeconds: 0.1)

    func testTheFirstSliceIsNotDelayed() {
        XCTAssertEqual(pacer.secondsToWait(beforeSlice: 0, elapsed: 0), 0)
    }

    func testASliceWaitsUntilItsPlaceInTheTimeline() {
        // Slice 10 belongs at one second in; nothing has happened yet.
        XCTAssertEqual(pacer.secondsToWait(beforeSlice: 10, elapsed: 0), 1.0, accuracy: 0.0001)
    }

    func testTheWaitIsWhatIsLeftOfIt() {
        XCTAssertEqual(pacer.secondsToWait(beforeSlice: 10, elapsed: 0.7), 0.3, accuracy: 0.0001)
    }

    func testAFeedThatHasFallenBehindDoesNotWait() {
        // Never negative: a consumer that is already late must not be told to
        // travel backwards, and the point of pacing is to avoid outrunning the
        // clock rather than to hold to it exactly.
        XCTAssertEqual(pacer.secondsToWait(beforeSlice: 10, elapsed: 5), 0)
    }

    func testItPacesAgainstTheStartRatherThanTheLastSlice() {
        // Per-slice sleeps accumulate every overshoot, so an hour of audio ends
        // up taking longer than an hour. Each slice is placed against the start
        // instead, which lets a late one be followed by a short wait.
        let late = pacer.secondsToWait(beforeSlice: 100, elapsed: 9.5)
        XCTAssertEqual(late, 0.5, accuracy: 0.0001)
    }
}
