import XCTest

@testable import AynCore

final class ArabicGateTests: XCTestCase {
    func testPlainArabicIsKept() {
        XCTAssertEqual(ArabicGate.verdict(for: "كيف حالك اليوم"), .keep)
    }

    func testCodeSwitchedSpeechIsKept() {
        XCTAssertEqual(
            ArabicGate.verdict(for: "يعني the deadline is tomorrow"), .keep,
            "one Arabic letter is enough — dropping mixed speech loses real content")
    }

    func testShortArabicAnswerIsKept() {
        XCTAssertEqual(ArabicGate.verdict(for: "لا"), .keep, "two letters is a whole answer")
    }

    func testEnglishIsDropped() {
        XCTAssertEqual(ArabicGate.verdict(for: "Hi, how are you doing today?"), .drop)
    }

    func testEmptyTextIsDropped() {
        XCTAssertEqual(ArabicGate.verdict(for: "   \n "), .drop)
    }

    func testBracketedTagAloneIsDropped() {
        XCTAssertEqual(ArabicGate.verdict(for: "(laughs)"), .drop)
        XCTAssertEqual(ArabicGate.verdict(for: "[Laughter]"), .drop)
        XCTAssertEqual(ArabicGate.verdict(for: "<cough>"), .drop)
    }

    func testBracketedTagIsStrippedButArabicSurvives() {
        XCTAssertEqual(ArabicGate.verdict(for: "[laughs] نعم أكيد"), .keep)
    }

    func testWrittenLaughterIsDropped() {
        XCTAssertEqual(ArabicGate.verdict(for: "ههههه"), .drop)
        XCTAssertEqual(ArabicGate.verdict(for: "هاهاها"), .drop)
        XCTAssertEqual(ArabicGate.verdict(for: "خخخخ"), .drop)
        XCTAssertEqual(ArabicGate.verdict(for: "haha"), .drop)
        XCTAssertEqual(ArabicGate.verdict(for: "hmm"), .drop)
    }

    func testLaughterMixedAcrossScriptsIsDropped() {
        XCTAssertEqual(
            ArabicGate.verdict(for: "هههه haha"), .drop,
            "every token is a noise, so there is nothing to caption")
    }

    func testRealWordsBuiltFromLaughterLettersAreKept() {
        XCTAssertEqual(
            ArabicGate.verdict(for: "هيا بنا"), .keep,
            "three distinct letters is a word, not a laugh")
        XCTAssertEqual(
            ArabicGate.verdict(for: "بابا"), .keep,
            "repetition alone is not laughter — the letters must be laughter letters")
    }

    func testLaughterNextToSpeechIsKept() {
        XCTAssertEqual(
            ArabicGate.verdict(for: "ههه نعم صحيح"), .keep,
            "only an all-noise segment is worthless")
    }

    func testRepeatedTokenLoopIsDropped() {
        XCTAssertEqual(
            ArabicGate.verdict(for: "شكرا شكرا شكرا شكرا شكرا"), .drop,
            "the decoder looping on one token is not speech")
    }

    func testRepeatedTokenBelowTheLoopThresholdIsKept() {
        XCTAssertEqual(ArabicGate.verdict(for: "شكرا شكرا"), .keep)
    }

    func testArabicDigitsAloneAreDropped() {
        XCTAssertEqual(
            ArabicGate.verdict(for: "١٢٣"), .drop,
            "Arabic-Indic digits are not Arabic letters")
    }
}
