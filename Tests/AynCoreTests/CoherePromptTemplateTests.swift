import XCTest

@testable import AynCore

final class CoherePromptTemplateTests: XCTestCase {
    /// Index in this array is the token id, matching the manifest's `id_to_token`.
    private let idToToken = [
        "<|startoftranscript|>", "<|en|>", "<|ar|>", "<|fr|>", "<|transcribe|>", "<|unklang|>",
    ]

    func testLanguageTokenIsReplacedWithAutoDetect() {
        // Template asks for English; index 5 is <|unklang|>.
        let ids = CoherePromptTemplate.promptIDs(template: [0, 1, 4], idToToken: idToToken)

        XCTAssertEqual(ids, [0, 5, 4])
    }

    func testNonLanguageTokensAreUntouched() {
        let ids = CoherePromptTemplate.promptIDs(template: [0, 4], idToToken: idToToken)

        XCTAssertEqual(ids, [0, 4], "no language slot means nothing to substitute")
    }

    func testEveryLanguageSlotIsReplaced() {
        let ids = CoherePromptTemplate.promptIDs(template: [1, 3], idToToken: idToToken)

        XCTAssertEqual(ids, [5, 5], "the manifest ships two language slots, not one")
    }

    func testArabicIsNotSubstitutedIn() {
        let ids = CoherePromptTemplate.promptIDs(template: [1], idToToken: idToToken)

        XCTAssertNotEqual(
            ids, [2],
            "naming Arabic makes the decoder invent Arabic for English speech")
    }

    func testTemplateIsReturnedUnchangedWhenAutoDetectIsAbsent() {
        let ids = CoherePromptTemplate.promptIDs(
            template: [0, 1],
            idToToken: ["<|startoftranscript|>", "<|en|>"]
        )

        XCTAssertEqual(ids, [0, 1], "substituting a token the model lacks would corrupt the prompt")
    }

    func testEmptyTemplateStaysEmpty() {
        XCTAssertEqual(CoherePromptTemplate.promptIDs(template: [], idToToken: idToToken), [])
    }
}
