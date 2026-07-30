import XCTest

@testable import TranscriptCore

final class CoherePromptTemplateTests: XCTestCase {
    /// Index in this array is the token id, matching the manifest's `id_to_token`.
    private let idToToken = ["<|startoftranscript|>", "<|en|>", "<|ar|>", "<|fr|>", "<|transcribe|>"]

    func testLanguageTokenIsReplacedWithArabic() {
        // Template asks for English; index 2 is <|ar|>.
        let ids = CoherePromptTemplate.promptIDs(template: [0, 1, 4], idToToken: idToToken)

        XCTAssertEqual(ids, [0, 2, 4])
    }

    func testNonLanguageTokensAreUntouched() {
        let ids = CoherePromptTemplate.promptIDs(template: [0, 4], idToToken: idToToken)

        XCTAssertEqual(ids, [0, 4], "no language slot means nothing to substitute")
    }

    func testEveryLanguageSlotIsReplaced() {
        let ids = CoherePromptTemplate.promptIDs(template: [1, 3], idToToken: idToToken)

        XCTAssertEqual(ids, [2, 2])
    }

    func testTemplateIsReturnedUnchangedWhenArabicIsAbsent() {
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
