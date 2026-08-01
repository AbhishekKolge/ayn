import XCTest

@testable import AynCore

/// A recogniser that takes a fixed time to decode, so a test can put the decode
/// queue under the pressure a real model puts it under.
private actor SlowRecognizer: SpeechRecognizer {
    nonisolated let maxSegmentSamples = 96_000
    private let seconds: Double
    private(set) var decoded = 0

    init(secondsPerDecode: Double) { seconds = secondsPerDecode }

    func load(progress: @escaping (Double) -> Void) async throws {}

    func transcribe(_ samples: [Float]) async throws -> String {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        decoded += 1
        return "مرحبا كيف حالك اليوم"
    }
}

private actor StubTranslator: Translating {
    func load(progress: @Sendable @escaping (Double) -> Void) async throws {}

    func translate(
        _ arabic: String,
        context: [TranslationExchange],
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String {
        "hello how are you today"
    }
}

/// Ends an utterance at every buffer, so one `append` is one segment and a test
/// can say exactly how many segments it is producing.
private actor EveryBufferDetector: VoiceActivityDetecting {
    func load(progress: @escaping (Double) -> Void) async throws {}
    func process(_ samples: [Float]) async -> Bool { true }
    func reset() async {}
}

final class CaptionPipelineTests: XCTestCase {
    /// 100 ms of something loud enough to be buffered. The detector decides
    /// where utterances end here, so the contents do not matter.
    private func buffer() -> [Float] {
        Array(repeating: 0.2, count: AudioSegmenter.sampleRate / 10)
    }

    private func makePipeline(
        secondsPerDecode: Double, store: CaptionStore
    ) -> (CaptionPipeline, SlowRecognizer) {
        let recognizer = SlowRecognizer(secondsPerDecode: secondsPerDecode)
        let pipeline = CaptionPipeline(
            transcriber: recognizer,
            translator: StubTranslator(),
            detector: EveryBufferDetector(),
            store: store
        )
        return (pipeline, recognizer)
    }

    /// Polls until the store is waiting on at least one segment.
    ///
    /// Generous rather than tight: it returns the moment the condition holds,
    /// so the budget only costs anything when the answer is going to be a
    /// failure anyway — and a shared CI runner is slower than the machine this
    /// was written on in ways that have nothing to do with the code.
    private func waitForSegmentInFlight(_ store: CaptionStore) async -> Bool {
        for _ in 0..<600 {
            if await MainActor.run(body: { store.isSegmentInFlight }) { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }

    /// The symptom the caps had to fix: a segment thrown away by a full queue is
    /// one the store is still waiting for, and the status dot spins for the rest
    /// of the session unless the drop retires it too.
    func testNothingIsLeftOutstandingWhenTheQueuesDrop() async throws {
        let store = await CaptionStore()
        let (pipeline, _) = makePipeline(secondsPerDecode: 0.05, store: store)

        await pipeline.begin()
        // Far more than the four-deep decode queue can hold at this speed.
        for _ in 0..<30 { pipeline.append(buffer()) }
        await pipeline.finish()

        let inFlight = await MainActor.run { store.isSegmentInFlight }
        XCTAssertFalse(
            inFlight,
            "every segment must end as a caption or as a discard, never as a wait with no end")
    }

    func testTheCapsDropSegmentsWhenTheDecoderCannotKeepUp() async throws {
        let store = await CaptionStore()
        let (pipeline, recognizer) = makePipeline(secondsPerDecode: 0.05, store: store)

        await pipeline.begin()
        for _ in 0..<30 { pipeline.append(buffer()) }
        await pipeline.finish()

        let decoded = await recognizer.decoded
        XCTAssertGreaterThan(decoded, 0, "precondition: the pipeline ran")
        XCTAssertLessThan(
            decoded, 30,
            "a decoder this far behind must lose the segments furthest from being live")
    }

    /// `--file` turns the caps off because a file is its own bound, and a debug
    /// path that quietly decodes less than it was handed is worse than one that
    /// buffers.
    func testNothingIsDroppedWhenTheCapsAreOff() async throws {
        let store = await CaptionStore()
        let (pipeline, recognizer) = makePipeline(secondsPerDecode: 0.005, store: store)
        pipeline.dropsWhenBehind = false

        await pipeline.begin()
        for _ in 0..<30 { pipeline.append(buffer()) }
        await pipeline.finish()

        let decoded = await recognizer.decoded
        XCTAssertEqual(decoded, 30, "with the caps off every segment handed over is decoded")
    }

    /// `begin` tears down whatever it finds as a backstop against a caller that
    /// never called `finish`, and that teardown closes the queues without
    /// draining them.
    func testASecondBeginRetiresTheSegmentsTheFirstLeftBehind() async throws {
        let store = await CaptionStore()
        let (pipeline, _) = makePipeline(secondsPerDecode: 0.05, store: store)

        await pipeline.begin()
        for _ in 0..<10 { pipeline.append(buffer()) }

        // `append` only yields to the audio stream; the consumer that turns
        // those buffers into segments runs afterwards. Tearing down before it
        // has produced any would leave nothing outstanding and assert nothing.
        let began = await waitForSegmentInFlight(store)
        XCTAssertTrue(began, "precondition: the first session has segments in flight")

        await pipeline.begin()

        let inFlight = await MainActor.run { store.isSegmentInFlight }
        XCTAssertFalse(
            inFlight,
            "a session dropped without draining must not hold the marker on forever")

        await pipeline.finish()
    }
}
