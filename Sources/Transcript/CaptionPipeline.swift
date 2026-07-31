import Foundation
import TranscriptCore

/// Segment audio, decode Arabic, translate to English, publish captions.
///
/// Decode and translation are two independent serial queues, not one. A slow
/// translation must not stall audio decoding, and both must stay ordered.
public final class CaptionPipeline {
    /// Called for every finished caption, for the headless `--file` path.
    public var onCaption: ((Int, String) -> Void)?

    private let transcriber: ArabicTranscriber
    private let translator: Translator
    private let store: CaptionStore

    private var segmenter: AudioSegmenter?
    private var nextIndex = 0

    private var decodeContinuation: AsyncStream<(Int, [Float])>.Continuation?
    private var decodeTask: Task<Void, Never>?
    private var translateContinuation: AsyncStream<(Int, String)>.Continuation?
    private var translateTask: Task<Void, Never>?

    /// Rolling context for the translator. Only the last few matter, but the
    /// prompt builder takes the whole array and slices it itself.
    private var history: [TranslationExchange] = []

    public init(transcriber: ArabicTranscriber, translator: Translator, store: CaptionStore) {
        self.transcriber = transcriber
        self.translator = translator
        self.store = store
    }

    /// Loads both models and runs one throwaway inference through each.
    ///
    /// Loading weights is not enough. MLX compiles its Metal kernels on the
    /// first generation and CoreML compiles its graph on the first decode:
    /// measured cold, that is 51 s for one translation and 15 s for one decode,
    /// against 1.3 s and 0.4 s warm. Without this the first caption of a call
    /// arrives about a minute late, which is the caption you most need.
    public func prepare(progress: @escaping @Sendable (String, Double) -> Void) async throws {
        try await transcriber.load { progress("speech model", $0) }
        progress("warming speech model", 0)
        // Four seconds, not one: the decoder's cost tracks the chunk shape it is
        // handed, and real segments are seconds long. Warming on a shorter
        // buffer leaves the first real decode to pay the compile.
        _ = try? await transcriber.transcribe(
            [Float](repeating: 0, count: AudioSegmenter.sampleRate * 4))

        try await translator.load { progress("translation model", $0) }
        progress("warming translation model", 0)
        let warmStarted = Date()
        do {
            // A sentence, not a word: MLX compiles kernels per tensor shape, so
            // warming on a one-token prompt leaves the real ones uncompiled.
            let warm = try await translator.translate(
                "السلام عليكم كيف حالك اليوم ان شاء الله تكون بخير",
                context: [
                    TranslationExchange(arabic: "صباح الخير", english: "Good morning"),
                    TranslationExchange(arabic: "كيف حالك", english: "How are you"),
                ]
            )
            if logTimings {
                FileHandle.standardError.write(
                    String(
                        format: "  warm-translate %.2fs -> %@\n",
                        Date().timeIntervalSince(warmStarted), warm
                    ).data(using: .utf8)!)
            }
        } catch {
            FileHandle.standardError.write(
                "  warm-translate failed: \(error.localizedDescription)\n".data(using: .utf8)!)
        }
    }

    public func begin() async {
        // The cap comes from the model manifest, which `prepare` has already
        // loaded. Reading it is an actor hop, which is why `begin` is async.
        let cap = await transcriber.maxSegmentSamples
        segmenter = AudioSegmenter(maxSegmentSamples: cap) { [weak self] samples in
            self?.enqueueDecode(samples)
        }

        let (decodeStream, decodeContinuation) = AsyncStream<(Int, [Float])>.makeStream()
        self.decodeContinuation = decodeContinuation
        decodeTask = Task { [weak self] in
            for await (index, samples) in decodeStream {
                await self?.decode(index: index, samples: samples)
            }
        }

        let (translateStream, translateContinuation) = AsyncStream<(Int, String)>.makeStream()
        self.translateContinuation = translateContinuation
        translateTask = Task { [weak self] in
            for await (index, arabic) in translateStream {
                await self?.translate(index: index, arabic: arabic)
            }
        }
    }

    public func append(_ samples: [Float]) {
        segmenter?.append(samples)
    }

    /// Closes both queues and waits for every in-flight segment to land.
    public func finish() async {
        segmenter?.flush()
        segmenter = nil

        // Decode first: it is what still feeds the translate queue, so closing
        // that one first would drop the last segment's translation.
        decodeContinuation?.finish()
        decodeContinuation = nil
        await decodeTask?.value
        decodeTask = nil

        translateContinuation?.finish()
        translateContinuation = nil
        await translateTask?.value
        translateTask = nil
    }

    private func enqueueDecode(_ samples: [Float]) {
        let index = nextIndex
        nextIndex += 1
        Log.write(
            String(
                format: "segment[%d] cut at %.1fs of audio", index,
                Double(samples.count) / Double(AudioSegmenter.sampleRate)))
        let store = self.store
        Task { @MainActor in store.beginSegment(index: index) }
        decodeContinuation?.yield((index, samples))
    }

    /// Per-stage timings on stderr. Kept because the two queues can overlap,
    /// which makes wall-clock alone useless for telling a slow stage from a
    /// contended one.
    public var logTimings = false

    private func decode(index: Int, samples: [Float]) async {
        let store = self.store
        let started = Date()
        do {
            let arabic = try await transcriber.transcribe(samples)
            let decodeLine = String(
                format: "decode[%d] %.2fs (%.1fs audio)", index,
                Date().timeIntervalSince(started),
                Double(samples.count) / Double(AudioSegmenter.sampleRate))
            Log.write(decodeLine)
            if logTimings {
                FileHandle.standardError.write("  \(decodeLine)\n".data(using: .utf8)!)
            }
            // A blank decode still has to reach the store so ordering advances
            // and the in-flight marker clears.
            guard !arabic.isEmpty else {
                await MainActor.run { store.complete(index: index, text: "") }
                return
            }
            translateContinuation?.yield((index, arabic))
        } catch {
            // One bad segment never kills the session.
            await MainActor.run { store.fail(index: index) }
        }
    }

    private func translate(index: Int, arabic: String) async {
        let store = self.store
        let started = Date()
        var english = try? await translator.translate(arabic, context: history)
        let translateLine = String(
            format: "translate[%d] %.2fs (%d words)", index,
            Date().timeIntervalSince(started),
            arabic.split(whereSeparator: { $0.isWhitespace }).count)
        Log.write(translateLine)
        if logTimings {
            FileHandle.standardError.write("  \(translateLine)\n".data(using: .utf8)!)
        }
        if english?.isEmpty ?? true {
            // One retry: a token-cap trip or a transient MLX failure usually
            // succeeds the second time.
            english = try? await translator.translate(arabic, context: history)
        }

        guard let english, !english.isEmpty else {
            await MainActor.run { store.fail(index: index) }
            return
        }

        history.append(TranslationExchange(arabic: arabic, english: english))
        if history.count > TranslationPrompt.contextWindow {
            history.removeFirst(history.count - TranslationPrompt.contextWindow)
        }

        await MainActor.run { store.complete(index: index, text: english) }
        onCaption?(index, english)
    }
}
