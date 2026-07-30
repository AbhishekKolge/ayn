import XCTest

@testable import TranscriptCore

final class TranslationPromptTests: XCTestCase {
    private let exchange1 = TranslationExchange(arabic: "أ", english: "A")
    private let exchange2 = TranslationExchange(arabic: "ب", english: "B")
    private let exchange3 = TranslationExchange(arabic: "ج", english: "C")

    func testMessagesStartWithSystemPromptAndEndWithCurrentSegment() {
        let messages = TranslationPrompt.messages(arabic: "مرحبا", context: [])

        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.first?.role, .system)
        XCTAssertEqual(messages.first?.content, TranslationPrompt.systemPrompt)
        XCTAssertEqual(messages.last?.role, .user)
        XCTAssertEqual(messages.last?.content, "مرحبا")
    }

    func testContextBecomesAlternatingUserAssistantTurns() {
        let messages = TranslationPrompt.messages(arabic: "مرحبا", context: [exchange1])

        XCTAssertEqual(messages.count, 4, "system + one exchange (2 turns) + current")
        XCTAssertEqual(messages[1].role, .user)
        XCTAssertEqual(messages[1].content, "أ")
        XCTAssertEqual(messages[2].role, .assistant)
        XCTAssertEqual(messages[2].content, "A")
    }

    func testOnlyTheLastTwoExchangesAreKept() {
        let messages = TranslationPrompt.messages(
            arabic: "مرحبا",
            context: [exchange1, exchange2, exchange3]
        )

        XCTAssertEqual(messages.count, 6, "system + two exchanges (4 turns) + current")
        XCTAssertEqual(messages[1].content, "ب", "the oldest exchange is dropped")
        XCTAssertEqual(messages[3].content, "ج")
    }

    func testMaxTokensScalesWithSourceLength() {
        // 40 whitespace-separated words.
        let arabic = Array(repeating: "كلمة", count: 40).joined(separator: " ")

        XCTAssertEqual(TranslationPrompt.maxTokens(forArabic: arabic), 100, "40 * 2.5")
    }

    func testMaxTokensHasAFloorForVeryShortInput() {
        XCTAssertEqual(TranslationPrompt.maxTokens(forArabic: "نعم"), 32)
    }

    func testMaxTokensIsCappedForRunawayInput() {
        let arabic = Array(repeating: "كلمة", count: 5000).joined(separator: " ")

        XCTAssertEqual(TranslationPrompt.maxTokens(forArabic: arabic), 512)
    }

    func testMaxTokensHandlesEmptyInput() {
        XCTAssertEqual(TranslationPrompt.maxTokens(forArabic: "   "), 32)
    }
}
