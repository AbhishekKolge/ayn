import XCTest

@testable import TranscriptCore

final class AudioSegmenterTests: XCTestCase {
    /// A 440 Hz tone at amplitude 0.3 has RMS ~0.212, far above the 0.005 silence floor.
    private func tone(seconds: Double) -> [Float] {
        let count = Int(Double(AudioSegmenter.sampleRate) * seconds)
        return (0..<count).map { index in
            0.3 * sin(2 * .pi * 440 * Float(index) / Float(AudioSegmenter.sampleRate))
        }
    }

    private func silence(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(Double(AudioSegmenter.sampleRate) * seconds))
    }

    func testSilenceAloneProducesNoSegment() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(silence(seconds: 2.0))

        XCTAssertTrue(segments.isEmpty)
    }

    func testFlushDiscardsSilenceOnlyBuffer() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(silence(seconds: 2.0))
        segmenter.flush()

        XCTAssertTrue(segments.isEmpty)
    }

    func testSpeechThenSilenceClosesOneSegment() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(tone(seconds: 1.5))
        segmenter.append(silence(seconds: 0.7))

        // Closes once silence reaches 0.4 s, so the segment is 1.5 s + 0.4 s.
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.count, Int(Double(AudioSegmenter.sampleRate) * 1.9))
    }

    func testSpeechBelowMinimumWaitsForFlush() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(tone(seconds: 0.3))
        segmenter.append(silence(seconds: 1.0))
        XCTAssertTrue(segments.isEmpty, "0.3 s of speech is below the 0.4 s close threshold")

        segmenter.flush()
        XCTAssertEqual(segments.count, 1, "flush emits it because 0.3 s clears the 0.3 s floor")
        XCTAssertEqual(segments.first?.count, Int(Double(AudioSegmenter.sampleRate) * 1.3))
    }

    func testShortUtteranceClosesQuickly() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(tone(seconds: 0.5))
        segmenter.append(silence(seconds: 0.5))

        XCTAssertEqual(segments.count, 1, "half a second of speech is a caption-sized turn")
        XCTAssertEqual(
            segments.first?.count, Int(Double(AudioSegmenter.sampleRate) * 0.9),
            "0.5 s speech + 0.4 s trailing silence")
    }

    func testRoomToneIsNotMistakenForSpeech() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        // RMS ~0.021, above the old 0.005 floor and below the current 0.04 one.
        let hum = (0..<(AudioSegmenter.sampleRate * 3)).map { index in
            0.03 * sin(2 * .pi * 60 * Float(index) / Float(AudioSegmenter.sampleRate))
        }
        segmenter.append(hum)
        segmenter.flush()

        XCTAssertTrue(segments.isEmpty, "a noise floor must not read as speech and defeat cutting")
    }

    func testContinuousSpeechClosesAtDefaultCap() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(tone(seconds: 20.0))

        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.count, AudioSegmenter.sampleRate * 15)
    }

    func testFlushIsIdempotent() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(tone(seconds: 0.5))
        segmenter.flush()
        segmenter.flush()

        XCTAssertEqual(segments.count, 1)
    }

    func testCustomCapClosesEarlier() {
        var segments: [[Float]] = []
        let cap = AudioSegmenter.sampleRate * 8
        let segmenter = AudioSegmenter(maxSegmentSamples: cap) { segments.append($0) }

        segmenter.append(tone(seconds: 20.0))

        XCTAssertEqual(segments.count, 2, "20 s of speech fills two 8 s segments")
        XCTAssertEqual(segments.first?.count, cap)
    }

    func testCustomCapBelowFrameSizeFallsBackToOneFrame() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter(maxSegmentSamples: 10) { segments.append($0) }

        segmenter.append(tone(seconds: 0.5))

        XCTAssertFalse(segments.isEmpty, "a cap smaller than a 100 ms frame must still emit")
        XCTAssertEqual(segments.first?.count, AudioSegmenter.sampleRate / 10)
    }
}
