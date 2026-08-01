import XCTest

@testable import AynCore

@MainActor
final class CaptionStoreTests: XCTestCase {
    func testCompletedSegmentsAppearInOrder() {
        let store = CaptionStore()

        store.complete(index: 0, text: "one")
        store.complete(index: 1, text: "two")

        XCTAssertEqual(store.lines, ["one", "two"])
    }

    func testOnlyTheLastThreeLinesAreKept() {
        let store = CaptionStore()

        for (index, text) in ["one", "two", "three", "four"].enumerated() {
            store.complete(index: index, text: text)
        }

        XCTAssertEqual(store.lines, ["two", "three", "four"])
    }

    func testOutOfOrderSegmentIsDropped() {
        let store = CaptionStore()

        store.complete(index: 1, text: "second")
        let accepted = store.complete(index: 0, text: "first")

        XCTAssertFalse(accepted)
        XCTAssertEqual(store.lines, ["second"], "a late arrival must not scramble the captions")
    }

    func testDuplicateIndexIsDropped() {
        let store = CaptionStore()

        store.complete(index: 0, text: "one")
        let accepted = store.complete(index: 0, text: "one again")

        XCTAssertFalse(accepted)
        XCTAssertEqual(store.lines, ["one"])
    }

    func testEmptyTranscriptIsNotShownButStillAdvancesOrdering() {
        let store = CaptionStore()

        store.complete(index: 0, text: "   ")
        XCTAssertEqual(store.lines, [], "a blank decode must not push a blank caption")

        store.complete(index: 1, text: "real")
        XCTAssertEqual(store.lines, ["real"])
    }

    func testInFlightIsSetWhileASegmentIsOutstanding() {
        let store = CaptionStore()

        XCTAssertFalse(store.isSegmentInFlight)
        store.beginSegment(index: 0)
        XCTAssertTrue(store.isSegmentInFlight)
        store.complete(index: 0, text: "done")
        XCTAssertFalse(store.isSegmentInFlight)
    }

    func testInFlightSurvivesUntilTheLastOutstandingSegmentLands() {
        let store = CaptionStore()

        store.beginSegment(index: 0)
        store.beginSegment(index: 1)
        store.complete(index: 0, text: "one")

        XCTAssertTrue(store.isSegmentInFlight, "segment 1 is still outstanding")
        store.complete(index: 1, text: "two")
        XCTAssertFalse(store.isSegmentInFlight)
    }

    func testFailureShowsAMarkerAndClearsInFlight() {
        let store = CaptionStore()

        store.beginSegment(index: 0)
        store.fail(index: 0)

        XCTAssertEqual(store.lines, ["⚠"])
        XCTAssertFalse(store.isSegmentInFlight)
    }

    func testDiscardClearsInFlightWithoutShowingAnything() {
        let store = CaptionStore()

        store.beginSegment(index: 0)
        store.discard(index: 0)

        XCTAssertEqual(store.lines, [], "a segment dropped under load has nothing to show")
        XCTAssertFalse(store.isSegmentInFlight)
    }

    func testDiscardLeavesOrderingToTheSegmentsThatSurvive() {
        let store = CaptionStore()

        store.beginSegment(index: 0)
        store.beginSegment(index: 1)
        store.discard(index: 1)

        XCTAssertTrue(
            store.complete(index: 0, text: "still in flight"),
            "dropping a queued segment must not suppress one already being worked on")
        XCTAssertEqual(store.lines, ["still in flight"])
    }

    func testDiscardOutstandingRetiresEverySegmentStillInFlight() {
        let store = CaptionStore()

        store.beginSegment(index: 0)
        store.beginSegment(index: 1)
        store.beginSegment(index: 2)
        store.complete(index: 0, text: "landed")
        store.discardOutstanding()

        XCTAssertFalse(
            store.isSegmentInFlight,
            "a session dropped without draining must not hold the marker on forever")
        XCTAssertEqual(store.lines, ["landed"], "captions already on screen survive the teardown")
    }

    func testDiscardOutstandingLeavesOrderingAlone() {
        let store = CaptionStore()

        store.beginSegment(index: 0)
        store.beginSegment(index: 1)
        store.complete(index: 1, text: "one")
        store.discardOutstanding()

        // Segment indices are monotonic for the life of the process, so the
        // next session carries on from where this one stopped and the ordering
        // guard has to carry on with it.
        store.beginSegment(index: 2)
        XCTAssertTrue(store.complete(index: 2, text: "two"))
        XCTAssertFalse(
            store.complete(index: 0, text: "stranded"),
            "a segment the teardown gave up must not reappear behind the ones that landed")
        XCTAssertEqual(store.lines, ["one", "two"])
    }

    func testClearResetsEverything() {
        let store = CaptionStore()

        store.beginSegment(index: 0)
        store.complete(index: 0, text: "one")
        store.clear()

        XCTAssertEqual(store.lines, [])
        XCTAssertFalse(store.isSegmentInFlight)
        XCTAssertTrue(store.complete(index: 0, text: "one"), "ordering restarts after a clear")
    }

    func testPendingIsHeldOutOfTheSettledLines() {
        let store = CaptionStore()

        store.complete(index: 0, text: "settled")
        store.setPending("still being writ")

        XCTAssertEqual(
            store.lines, ["settled"],
            "an unfinished caption must not enter the history and scroll a real one off")
        XCTAssertEqual(store.pending, "still being writ")
    }

    func testCompletionMovesThePendingLineIntoTheHistory() {
        let store = CaptionStore()

        store.setPending("half a sen")
        store.complete(index: 0, text: "half a sentence, finished")

        XCTAssertNil(store.pending)
        XCTAssertEqual(store.lines, ["half a sentence, finished"])
    }

    func testBlankFinalStillClearsThePendingLine() {
        let store = CaptionStore()

        store.setPending("misheard noise")
        store.complete(index: 0, text: "   ")

        XCTAssertNil(
            store.pending, "a half-written caption must not outlive the segment it belongs to")
        XCTAssertEqual(store.lines, [])
    }

    func testFailureClearsThePendingLine() {
        let store = CaptionStore()

        store.setPending("half a sen")
        store.beginSegment(index: 0)
        store.fail(index: 0)

        XCTAssertNil(store.pending)
        XCTAssertEqual(store.lines, ["⚠"])
    }

    func testEmptyPendingTextIsTreatedAsNone() {
        let store = CaptionStore()

        store.setPending("   ")

        XCTAssertNil(store.pending)
    }
}
