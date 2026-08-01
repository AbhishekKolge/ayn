import XCTest

@testable import AynCore

final class ReasoningFilterTests: XCTestCase {
    func testPlainOutputPassesThrough() {
        XCTAssertEqual(ReasoningFilter.stripped("  How are you?  "), "How are you?")
    }

    func testClosedThinkBlockIsRemoved() {
        XCTAssertEqual(
            ReasoningFilter.stripped("<think>the speaker greets</think>Hello"), "Hello")
    }

    /// The cap cut the model off mid-thought, so there is no translation under
    /// the reasoning to show.
    func testUnterminatedThinkBlockLeavesNothing() {
        XCTAssertEqual(ReasoningFilter.stripped("<think>let me consider"), "")
    }

    func testPartialPassesThroughOnceItIsPlainText() {
        XCTAssertEqual(ReasoningFilter.visiblePrefix("I've been wait"), "I've been wait")
    }

    /// The whole reason this exists: a chunk boundary can land inside the tag,
    /// and "<thi" is not something to put on screen.
    func testPartialTagIsHeldBack() {
        for prefix in ["<", "<t", "<th", "<thi", "<thin", "<think"] {
            XCTAssertEqual(
                ReasoningFilter.visiblePrefix("Hello \(prefix)"), "Hello",
                "\(prefix) should be held back")
        }
    }

    func testABracketThatIsNotATagIsShown() {
        XCTAssertEqual(ReasoningFilter.visiblePrefix("three <four"), "three <four")
    }

    func testPartialInsideAThinkBlockShowsNothing() {
        XCTAssertEqual(ReasoningFilter.visiblePrefix("<think>the speaker as"), "")
    }

    func testPartialAfterAClosedThinkBlockShowsTheTranslation() {
        XCTAssertEqual(
            ReasoningFilter.visiblePrefix("<think>a greeting</think>Good mor"), "Good mor")
    }
}
