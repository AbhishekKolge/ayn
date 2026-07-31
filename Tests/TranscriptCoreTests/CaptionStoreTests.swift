import XCTest

@testable import TranscriptCore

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

    func testClearResetsEverything() {
        let store = CaptionStore()

        store.beginSegment(index: 0)
        store.complete(index: 0, text: "one")
        store.clear()

        XCTAssertEqual(store.lines, [])
        XCTAssertFalse(store.isSegmentInFlight)
        XCTAssertTrue(store.complete(index: 0, text: "one"), "ordering restarts after a clear")
    }

    func testPreviewIsShownSeparatelyFromSettledLines() {
        let store = CaptionStore()

        store.complete(index: 0, text: "settled")
        store.setPreview("still speaking")

        XCTAssertEqual(store.lines, ["settled"], "a guess must not enter the caption history")
        XCTAssertEqual(store.preview, "still speaking")
    }

    func testSettledCaptionSupersedesThePreview() {
        let store = CaptionStore()

        store.setPreview("half a sen")
        store.complete(index: 0, text: "half a sentence, finished")

        XCTAssertNil(store.preview)
        XCTAssertEqual(store.lines, ["half a sentence, finished"])
    }

    func testBlankFinalStillClearsThePreview() {
        let store = CaptionStore()

        store.setPreview("misheard noise")
        store.complete(index: 0, text: "   ")

        XCTAssertNil(store.preview, "a guess must not outlive the utterance it guessed at")
        XCTAssertEqual(store.lines, [])
    }

    func testFailureClearsThePreview() {
        let store = CaptionStore()

        store.setPreview("half a sen")
        store.beginSegment(index: 0)
        store.fail(index: 0)

        XCTAssertNil(store.preview)
        XCTAssertEqual(store.lines, ["⚠"])
    }

    func testEmptyPreviewTextIsTreatedAsNoPreview() {
        let store = CaptionStore()

        store.setPreview("   ")

        XCTAssertNil(store.preview)
    }
}
