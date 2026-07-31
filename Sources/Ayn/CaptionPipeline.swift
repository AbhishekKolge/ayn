import Foundation
import AynCore

/// Segment audio, decode Arabic, translate to English, publish captions.
///
/// Decode and translation are two independent serial queues, not one. A slow
/// translation must not stall audio decoding, and both must stay ordered.
public final class CaptionPipeline {
    /// Called for every finished caption, for the headless `--file` path.
    public var onCaption: ((Int, String) -> Void)?

    private let detector = SpeechDetector()
    private let transcriber: ArabicTranscriber
    private let translator: Translator
    private let store: CaptionStore

    private var segmenter: AudioSegmenter?
    private var nextIndex = 0

    /// Capture delivers buffers every few milliseconds on its own thread, and
    /// both the segmenter and the VAD are stateful. Everything therefore goes
    /// through one ordered consumer: a Task per buffer let audio reach the VAD
    /// out of order and raced `cut()` against `append()` on a segmenter that is
    /// not thread-safe. The symptom was scrambled audio and invented
    /// transcripts — Cohere returned "I'm subscribing to this channel" for a
    /// greeting.
    private var audioContinuation: AsyncStream<[Float]>.Continuation?
    private var audioTask: Task<Void, Never>?

    private var decodeContinuation: AsyncStream<(Int, [Float])>.Continuation?
    private var decodeTask: Task<Void, Never>?
    private var translateContinuation: AsyncStream<(Int, String)>.Continuation?
    private var translateTask: Task<Void, Never>?

    /// Rolling context for the translator. Only the last few matter, but the
    /// prompt builder takes the whole array and slices it itself.
    private var history: [TranslationExchange] = []

    /// Keeps the weights resident between utterances.
    ///
    /// Idle for half a minute and macOS compresses several GB of model out of
    /// memory; the next utterance then pays to fault it all back. Measured on a
    /// live call that is a 14 s decode and a 17-30 s translation, recurring
    /// after every quiet stretch — which reads as "the app is slow" when the
    /// models are in fact fine and simply absent. A trivial inference on a
    /// timer is enough to keep the pages hot.
    private var keepWarmTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?

    /// Shows the sentence in progress before the speaker finishes it.
    ///
    /// Costs a decode and a translation per tick, which is close to the tick
    /// itself — the models run near continuously while someone is talking. That
    /// is the price of not waiting for the pause, and it is only affordable
    /// because the translator is 2.3 GB rather than 4.9 GB.
    /// Set `AYN_LIVE_PREVIEW=0` to turn it off without a rebuild — the
    /// cost is continuous, so it is worth being able to judge with and without.
    public var livePreview = ProcessInfo.processInfo.environment["AYN_LIVE_PREVIEW"] != "0"

    /// Captions Arabic only: English speech and non-speech noises produce no
    /// line at all.
    ///
    /// Two stages, and this switch has to disable both together — the filter
    /// before translation, and the prompt clause that produces the sentinel.
    /// Set `AYN_ARABIC_ONLY=0` to caption everything the decoder returns, which
    /// is the escape hatch if a 4B model starts skipping real Arabic.
    public var arabicOnly = ProcessInfo.processInfo.environment["AYN_ARABIC_ONLY"] != "0"

    /// A tick is skipped outright while the previous one is still running,
    /// rather than queued. FluidVoice does the same for the same reason: a
    /// preview that arrives after the caption it was guessing at is worse than
    /// no preview, and a backlog guarantees exactly that.
    private var previewInFlight = false

    /// Matches FluidVoice's interval for this recogniser.
    private static let previewInterval: UInt64 = 1_200_000_000
    private let activityLock = NSLock()
    private var lastActivityAt = Date()

    private func markActivity() {
        activityLock.lock()
        lastActivityAt = Date()
        activityLock.unlock()
    }

    private var idleSeconds: TimeInterval {
        activityLock.lock()
        defer { activityLock.unlock() }
        return Date().timeIntervalSince(lastActivityAt)
    }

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
        progress("voice detector", 0)
        try await detector.load { _ in }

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
        await detector.reset()
        // The VAD decides where utterances end; the segmenter only buffers and
        // enforces the cap.
        segmenter = AudioSegmenter(maxSegmentSamples: cap, externalCuts: true) {
            [weak self] samples in
            self?.enqueueDecode(samples)
        }

        let (audioStream, audioContinuation) = AsyncStream<[Float]>.makeStream()
        self.audioContinuation = audioContinuation
        audioTask = Task { [weak self] in
            for await samples in audioStream {
                guard let self else { return }
                self.segmenter?.append(samples)
                if await self.detector.process(samples) {
                    self.segmenter?.cut()
                }
            }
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

        previewTask = livePreview
            ? Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: Self.previewInterval)
                    guard let self, !Task.isCancelled else { return }
                    await self.updatePreview()
                }
            }
            : nil

        markActivity()
        keepWarmTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.idleSeconds >= 20 else { continue }
                await self.keepWarm()
            }
        }
    }

    /// Decodes and translates the sentence in progress, so text appears while
    /// the speaker is still talking rather than only after they stop.
    ///
    /// The result is a guess and is kept out of `lines` and out of `history`:
    /// feeding a half-heard fragment back as translator context would let one
    /// mistake steer the sentences after it.
    private func updatePreview() async {
        guard !previewInFlight, let open = segmenter?.openSegment else { return }
        previewInFlight = true
        defer { previewInFlight = false }

        guard let arabic = try? await transcriber.transcribe(open), !arabic.isEmpty else { return }
        // Without this the provisional line shows the English the settled
        // caption is about to suppress.
        if arabicOnly, ArabicGate.verdict(for: arabic) == .drop { return }

        guard
            let english = try? await translator.translate(
                arabic, context: [], arabicOnly: arabicOnly),
            !english.isEmpty
        else { return }
        if arabicOnly, TranslationPrompt.isSkip(english) { return }

        // The utterance may have closed while this was in flight, in which case
        // the settled caption already replaced it and this guess is stale.
        guard segmenter?.openSegment != nil else { return }

        let store = self.store
        await MainActor.run { store.setPreview(english) }
    }

    /// One cheap inference through each model, purely to keep their pages
    /// resident. Deliberately tiny: a quarter second of silence and two words.
    private func keepWarm() async {
        let started = Date()
        _ = try? await transcriber.transcribe(
            [Float](repeating: 0, count: AudioSegmenter.sampleRate / 4))
        _ = try? await translator.translate("نعم", context: [])
        markActivity()

        let elapsed = Date().timeIntervalSince(started)
        // Only worth a line when it was expensive — that is the paging this
        // exists to prevent, and seeing it means the interval is too long.
        if elapsed > 2 {
            Log.write(String(format: "keep-warm %.2fs (weights had been evicted)", elapsed))
        }
    }

    public func append(_ samples: [Float]) {
        audioContinuation?.yield(samples)
    }

    /// Closes both queues and waits for every in-flight segment to land.
    public func finish() async {
        previewTask?.cancel()
        previewTask = nil

        // Audio first: it is what still feeds segmentation, so closing a later
        // queue before it would drop the final utterance.
        audioContinuation?.finish()
        audioContinuation = nil
        await audioTask?.value
        audioTask = nil

        keepWarmTask?.cancel()
        keepWarmTask = nil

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
        markActivity()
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
            // and the in-flight marker clears. A filtered one is the same case:
            // it happened, and it has nothing worth showing.
            let filtered = arabicOnly && ArabicGate.verdict(for: arabic) == .drop
            guard !arabic.isEmpty, !filtered else {
                if filtered {
                    // The reason, never the text: this log exists alongside a
                    // promise that transcripts stay off disk.
                    Log.write("segment[\(index)] dropped, not Arabic speech")
                }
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
        markActivity()
        let started = Date()
        var english = try? await translator.translate(
            arabic, context: history, arabicOnly: arabicOnly)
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
            english = try? await translator.translate(
                arabic, context: history, arabicOnly: arabicOnly)
        }

        guard let english, !english.isEmpty else {
            await MainActor.run { store.fail(index: index) }
            return
        }

        if arabicOnly, TranslationPrompt.isSkip(english) {
            Log.write("segment[\(index)] skipped, translator judged it not Arabic")
            // Deliberately not appended to `history`: a skipped segment is not
            // an exchange, and carrying one forward as context would teach the
            // model to skip the segments after it.
            await MainActor.run { store.complete(index: index, text: "") }
            return
        }

        history.append(TranslationExchange(arabic: arabic, english: english))
        if history.count > TranslationPrompt.contextWindow {
            history.removeFirst(history.count - TranslationPrompt.contextWindow)
        }

        markActivity()
        await MainActor.run { store.complete(index: index, text: english) }
        onCaption?(index, english)
    }
}
