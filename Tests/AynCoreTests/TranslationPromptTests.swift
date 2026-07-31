import XCTest

@testable import AynCore

final class TranslationPromptTests: XCTestCase {
    private let exchange1 = TranslationExchange(arabic: "أ", english: "A")
    private let exchange2 = TranslationExchange(arabic: "ب", english: "B")
    private let exchange3 = TranslationExchange(arabic: "ج", english: "C")

    func testMessagesStartWithSystemPromptAndEndWithCurrentSegment() {
        let messages = TranslationPrompt.messages(arabic: "مرحبا", context: [])

        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.first?.role, .system)
        XCTAssertEqual(messages.first?.content, TranslationPrompt.arabicOnlySystemPrompt)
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

    func testFoldedSystemPromptEmitsNoSystemTurn() {
        let messages = TranslationPrompt.messages(
            arabic: "مرحبا", context: [], foldSystemIntoFirstUser: true)

        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0].role, .user)
        XCTAssertTrue(messages[0].content.contains(TranslationPrompt.systemPrompt))
        XCTAssertTrue(messages[0].content.hasSuffix("مرحبا"))
    }

    func testFoldedSystemPromptAttachesToTheOldestTurnNotTheCurrent() {
        let messages = TranslationPrompt.messages(
            arabic: "مرحبا", context: [exchange1], foldSystemIntoFirstUser: true)

        XCTAssertEqual(messages.count, 3, "one exchange (2 turns) + current, no system turn")
        XCTAssertTrue(
            messages[0].content.contains(TranslationPrompt.systemPrompt),
            "instructions belong on the first turn the model reads")
        XCTAssertTrue(messages[0].content.hasSuffix("أ"))
        XCTAssertFalse(messages[2].content.contains(TranslationPrompt.systemPrompt))
    }

    func testArabicOnlyIsTheDefaultAndInstructsTheSentinel() {
        let messages = TranslationPrompt.messages(arabic: "مرحبا", context: [])

        XCTAssertEqual(messages.first?.content, TranslationPrompt.arabicOnlySystemPrompt)
        XCTAssertTrue(
            messages.first?.content.contains(TranslationPrompt.skipSentinel) ?? false,
            "the model cannot emit a sentinel it was never given")
    }

    func testArabicOnlyCanBeTurnedOff() {
        let messages = TranslationPrompt.messages(
            arabic: "مرحبا", context: [], arabicOnly: false)

        XCTAssertEqual(messages.first?.content, TranslationPrompt.systemPrompt)
        XCTAssertFalse(
            messages.first?.content.contains(TranslationPrompt.skipSentinel) ?? true,
            "a model still told to skip would put the literal sentinel on screen")
    }

    func testArabicOnlyPromptBuildsOnTheBasePrompt() {
        XCTAssertTrue(
            TranslationPrompt.arabicOnlySystemPrompt.hasPrefix(TranslationPrompt.systemPrompt),
            "the translation instructions still apply to everything it does not skip")
    }

    func testFoldedArabicOnlyPromptCarriesTheSentinelInstruction() {
        let messages = TranslationPrompt.messages(
            arabic: "مرحبا", context: [], foldSystemIntoFirstUser: true)

        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages[0].content.contains(TranslationPrompt.skipSentinel))
    }

    func testSentinelIsRecognised() {
        XCTAssertTrue(TranslationPrompt.isSkip("<skip>"))
    }

    func testSentinelIsRecognisedThroughModelDressing() {
        // Small models wrap short answers and punctuate them. A caption reading
        // `"<skip>."` would defeat the point.
        XCTAssertTrue(TranslationPrompt.isSkip(" \"<skip>.\" "))
        XCTAssertTrue(TranslationPrompt.isSkip("<SKIP>"))
        XCTAssertTrue(TranslationPrompt.isSkip("skip"))
    }

    func testATranslationIsNotTheSentinel() {
        XCTAssertFalse(TranslationPrompt.isSkip("How are you today?"))
        XCTAssertFalse(TranslationPrompt.isSkip("Skip the first item"))
        XCTAssertFalse(TranslationPrompt.isSkip(""))
    }
}
