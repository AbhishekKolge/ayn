import Foundation

/// Rate-limits a translation in progress on its way to the screen.
///
/// Generation emits a chunk every few milliseconds. Each one is a hop to the
/// MainActor and a SwiftUI invalidation, and a caption that rewrites itself
/// sixty times a second reads as flicker rather than as writing.
private final class PartialThrottle: @unchecked Sendable {
    private static let interval: TimeInterval = 0.08
    private let lock = NSLock()
    private var lastEmit = Date.distantPast

    func shouldEmit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(lastEmit) >= Self.interval else { return false }
        lastEmit = now
        return true
    }
}

/// Segment audio, decode Arabic, translate to English, publish captions.
///
/// Decode and translation are two independent serial queues, not one. A slow
/// translation must not stall audio decoding, and both must stay ordered.
public final class CaptionPipeline {
    /// Called for every finished caption, for the headless `--file` path.
    public var onCaption: ((Int, String) -> Void)?

    /// A line describing what the process is holding, logged only when the
    /// keep-warm finds the weights were evicted — the one moment the number
    /// means something. Injected rather than called directly: the only thing
    /// that can answer it is MLX, and the pipeline is deliberately reachable
    /// without linking MLX.
    public var memoryDescription: (@Sendable () -> String)?

    private let detector: any VoiceActivityDetecting
    private let transcriber: any SpeechRecognizer

    /// The same recogniser again when it can decode incrementally, and nil when
    /// it cannot. Its presence is what routes a cut to `finishStreaming`
    /// instead of the decode queue.
    private let streaming: (any StreamingSpeechRecognizer)?

    private let translator: any Translating
    private let store: CaptionStore

    /// How much audio the consumer may fall behind before the oldest buffers
    /// are dropped.
    ///
    /// `AsyncStream` buffers without limit by default, which is not
    /// backpressure but its absence — a consumer that falls behind is a queue
    /// that grows for as long as the call lasts. Everything else the pipeline
    /// holds is bounded by construction; these three queues were the only
    /// places an hours-long session could accumulate.
    ///
    /// Capture delivers a buffer every ~20 ms, so this is about five seconds.
    /// Segmentation and the VAD together cost a small fraction of real time, so
    /// a five-second backlog is not a busy consumer that will catch up, it is a
    /// stalled one — and the newest audio is the audio worth keeping.
    private static let audioQueueDepth = 256

    /// Segments allowed to queue for a decode or a translation.
    ///
    /// Each one holds up to a 6 s window of samples, which is the only queued
    /// item large enough to matter in bytes — four of them is ~1.5 MB. A decode
    /// is 0.4-0.8 s and a translation 0.5-0.9 s, so four already means the
    /// caption at the back of the queue is seconds stale by the time it is
    /// drawn. Past that the captions are no longer live and dropping the oldest
    /// is what gets them back.
    private static let segmentQueueDepth = 4

    /// Whether a queue may drop when its consumer falls behind.
    ///
    /// True for live capture, where audio arrives for as long as the call lasts
    /// and a backlog therefore has no ceiling of its own. False for a file,
    /// which is its own bound: `--file` feeds slices in a tight loop rather
    /// than in real time, so the queues fill immediately on anything longer
    /// than the caps, and a debug path that quietly decodes less than it was
    /// given is worse than one that holds the whole file.
    public var dropsWhenBehind = true

    private var audioPolicy: AsyncStream<[Float]>.Continuation.BufferingPolicy {
        dropsWhenBehind ? .bufferingNewest(Self.audioQueueDepth) : .unbounded
    }

    private func segmentPolicy<T>() -> AsyncStream<T>.Continuation.BufferingPolicy {
        dropsWhenBehind ? .bufferingNewest(Self.segmentQueueDepth) : .unbounded
    }

    private var segmenter: AudioSegmenter?
    private var nextIndex = 0

    /// Cuts waiting for their transcript to be pulled out of the streaming
    /// recogniser. Only touched from the audio consumer, which is the only
    /// place a cut can happen and the only place the stream is fed.
    private var pendingSegments: [Int] = []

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

    /// Captions Arabic only: English speech and non-speech noises produce no
    /// line at all.
    ///
    /// This works because the decoder is asked which language it heard rather
    /// than told, so English arrives in Latin script and `ArabicGate` can see
    /// it. Set `AYN_ARABIC_ONLY=0` to caption everything the decoder returns,
    /// which then includes English translated as though it were Arabic.
    public var arabicOnly = ProcessInfo.processInfo.environment["AYN_ARABIC_ONLY"] != "0"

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

    public init(
        transcriber: any SpeechRecognizer,
        translator: any Translating,
        detector: any VoiceActivityDetecting,
        store: CaptionStore
    ) {
        self.transcriber = transcriber
        self.streaming = transcriber as? any StreamingSpeechRecognizer
        self.translator = translator
        self.detector = detector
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
        // A second `begin` without an intervening `finish` used to strand the
        // previous session's tasks: the keep-warm one is never cancelled and
        // goes on running an inference every 20 s for the life of the process,
        // and the three consumers sit on streams nothing will ever close. The
        // caller is not supposed to do this — `AppController` now holds the
        // Listen button until the drain completes — but the cost of it
        // happening anyway is a leak that only shows up hours later.
        await tearDown()

        // The cap comes from the model manifest, which `prepare` has already
        // loaded. Reading it is an actor hop, which is why `begin` is async.
        let cap = await transcriber.maxSegmentSamples
        await detector.reset()
        await streaming?.resetStreaming()
        pendingSegments.removeAll()
        // The VAD decides where utterances end; the segmenter only buffers and
        // enforces the cap.
        segmenter = AudioSegmenter(maxSegmentSamples: cap, externalCuts: true) {
            [weak self] samples in
            self?.enqueueSegment(samples)
        }

        let (audioStream, audioContinuation) = AsyncStream<[Float]>.makeStream(
            bufferingPolicy: audioPolicy)
        self.audioContinuation = audioContinuation
        audioTask = Task { [weak self] in
            for await samples in audioStream {
                guard let self else { return }
                self.segmenter?.append(samples)
                // Before the VAD, so that a cut in this same buffer finishes an
                // utterance the recogniser has already been given in full.
                if let streaming = self.streaming {
                    try? await streaming.appendStreaming(samples)
                }
                if await self.detector.process(samples) {
                    self.segmenter?.cut()
                }
                await self.drainPendingSegments()
            }
        }

        let (decodeStream, decodeContinuation) = AsyncStream<(Int, [Float])>.makeStream(
            bufferingPolicy: segmentPolicy())
        self.decodeContinuation = decodeContinuation
        decodeTask = Task { [weak self] in
            for await (index, samples) in decodeStream {
                await self?.decode(index: index, samples: samples)
            }
        }

        let (translateStream, translateContinuation) = AsyncStream<(Int, String)>.makeStream(
            bufferingPolicy: segmentPolicy())
        self.translateContinuation = translateContinuation
        translateTask = Task { [weak self] in
            for await (index, arabic) in translateStream {
                await self?.translate(index: index, arabic: arabic)
            }
        }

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

    /// One cheap inference through each model, purely to keep their pages
    /// resident. Deliberately tiny: a quarter second of silence and two words.
    private func keepWarm() async {
        // A streaming recogniser is decoding into state that `transcribe`
        // clears, so warming it mid-utterance would throw away what the speaker
        // has said so far.
        guard segmenter?.hasOpenSpeech != true else { return }

        let started = Date()
        _ = try? await transcriber.transcribe(
            [Float](repeating: 0, count: AudioSegmenter.sampleRate / 4))
        _ = try? await translator.translate("نعم", context: [])
        await streaming?.resetStreaming()
        markActivity()

        let elapsed = Date().timeIntervalSince(started)
        // Only worth a line when it was expensive — that is the paging this
        // exists to prevent, and seeing it means the interval is too long.
        if elapsed > 2 {
            Log.write(String(format: "keep-warm %.2fs (weights had been evicted)", elapsed))
            // Eviction is the moment the memory question is live, so this is
            // where the pool's size is worth a line: a cache sitting at its cap
            // next to evicted weights says the cap is still too high.
            if let memoryDescription { Log.write(memoryDescription()) }
        }
    }

    public func append(_ samples: [Float]) {
        guard let result = audioContinuation?.yield(samples) else { return }
        switch result {
        case .dropped(let discarded): noteAudioDrop(discarded.count)
        case .enqueued: reportAudioDrops()
        default: break
        }
    }

    /// Audio the queue gave up because the consumer was behind, in samples.
    ///
    /// Counted rather than logged per buffer: capture delivers one every ~20 ms,
    /// so a stall that wrote a line each would run the log to its 5 MB ceiling
    /// in minutes and take the reason it started with it.
    private let audioDropLock = NSLock()
    private var droppedAudioSamples = 0

    private func noteAudioDrop(_ samples: Int) {
        audioDropLock.lock()
        let first = droppedAudioSamples == 0
        droppedAudioSamples += samples
        audioDropLock.unlock()

        guard first else { return }
        Log.write("audio queue full, dropping the oldest buffers: the consumer is behind")
    }

    /// Closes out a run of drops, on the first buffer enqueued after one. A
    /// stall is then two lines — that it started, and what it cost — rather
    /// than one line per buffer for as long as it lasts.
    private func reportAudioDrops() {
        audioDropLock.lock()
        let dropped = droppedAudioSamples
        droppedAudioSamples = 0
        audioDropLock.unlock()

        guard dropped > 0 else { return }
        Log.write(
            String(
                format: "audio queue drained, %.1fs of audio lost",
                Double(dropped) / Double(AudioSegmenter.sampleRate)))
    }

    /// Forgets a run of drops without reporting it, for a session being torn
    /// down. Its own method because `NSLock` cannot be taken in an async
    /// function, and the only caller is one.
    private func forgetAudioDrops() {
        audioDropLock.lock()
        droppedAudioSamples = 0
        audioDropLock.unlock()
    }

    /// Retires a segment evicted from a full decode or translate queue.
    ///
    /// The queue hands back the element it gave up, which is not necessarily
    /// the one just yielded, so this retires whatever came back rather than
    /// assuming. Without it the segment stays in the store's outstanding set
    /// for the life of the session and the status dot never stops spinning.
    private func dropSegment(_ index: Int, from queue: String) {
        Log.write("segment[\(index)] dropped, \(queue) queue full")
        let store = self.store
        Task { @MainActor in store.discard(index: index) }
    }

    /// Drops the previous session's queues and tasks without draining them.
    ///
    /// `finish` is the orderly counterpart and the one a caller should use.
    /// This is for `begin` arriving on a pipeline that was never finished,
    /// where there is no session left to be orderly about and the only thing
    /// that matters is that nothing from it is still running. It deliberately
    /// does not flush the segmenter: that would push a stray utterance into a
    /// pipeline being rebuilt underneath it.
    private func tearDown() async {
        keepWarmTask?.cancel()
        keepWarmTask = nil

        audioContinuation?.finish()
        audioContinuation = nil
        audioTask?.cancel()
        audioTask = nil

        decodeContinuation?.finish()
        decodeContinuation = nil
        decodeTask?.cancel()
        decodeTask = nil

        translateContinuation?.finish()
        translateContinuation = nil
        translateTask?.cancel()
        translateTask = nil

        segmenter = nil
        pendingSegments.removeAll()
        forgetAudioDrops()

        // Everything above was closed without draining, so any segment still
        // sitting in a queue — or waiting on a streaming transcript — will
        // never reach `complete` or `fail`, and the store would hold it
        // outstanding for the rest of the process. Awaited rather than fired at
        // the MainActor, so it cannot land after the first segment of the
        // session being started and retire that one instead.
        let store = self.store
        await MainActor.run { store.discardOutstanding() }
    }

    /// Closes both queues and waits for every in-flight segment to land.
    public func finish() async {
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
        // The flush may have cut one last utterance, and the audio consumer
        // that would normally drain it has already stopped.
        await drainPendingSegments()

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

    /// Registers a finished utterance and starts it down the pipeline.
    ///
    /// Under a streaming recogniser the audio is already inside the model, so
    /// the samples are used only for the log line — the transcript comes from
    /// `finishStreaming`, which is why that case defers to the audio consumer
    /// rather than yielding to the decode queue.
    private func enqueueSegment(_ samples: [Float]) {
        let index = nextIndex
        nextIndex += 1
        Log.write(
            String(
                format: "segment[%d] cut at %.1fs of audio", index,
                Double(samples.count) / Double(AudioSegmenter.sampleRate)))
        let store = self.store
        Task { @MainActor in store.beginSegment(index: index) }

        if streaming != nil {
            // Drained on the audio consumer between one buffer and the next, so
            // this holds one cut at a time and needs no ceiling of its own.
            pendingSegments.append(index)
        } else if case .dropped(let discarded)? = decodeContinuation?.yield((index, samples)) {
            dropSegment(discarded.0, from: "decode")
        }
    }

    /// Pulls the transcript for every cut the streaming recogniser is holding.
    ///
    /// Runs on the audio consumer so that it happens between one buffer and the
    /// next: the recogniser has been given exactly this utterance and nothing
    /// of the one after it.
    private func drainPendingSegments() async {
        guard let streaming else { return }
        while !pendingSegments.isEmpty {
            let index = pendingSegments.removeFirst()
            markActivity()
            let started = Date()
            do {
                let arabic = try await streaming.finishStreaming()
                let line = String(
                    format: "decode[%d] %.2fs (streaming)", index,
                    Date().timeIntervalSince(started))
                Log.write(line)
                if logTimings {
                    FileHandle.standardError.write("  \(line)\n".data(using: .utf8)!)
                }
                await deliver(index: index, arabic: arabic)
            } catch {
                // One bad segment never kills the session.
                let store = self.store
                await MainActor.run { store.fail(index: index) }
            }
        }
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
            await deliver(index: index, arabic: arabic)
        } catch {
            // One bad segment never kills the session.
            await MainActor.run { store.fail(index: index) }
        }
    }

    /// Applies the language gate and hands what survives to the translator.
    private func deliver(index: Int, arabic: String) async {
        let store = self.store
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
            // The ordering verdict is discarded inside the closure rather than
            // outside it: `complete` is `@discardableResult`, but a
            // single-expression closure returns it anyway and that makes the
            // MainActor hop itself look like an unused result.
            await MainActor.run { _ = store.complete(index: index, text: "") }
            return
        }
        if case .dropped(let discarded)? = translateContinuation?.yield((index, arabic)) {
            dropSegment(discarded.0, from: "translate")
        }
    }

    private func translate(index: Int, arabic: String) async {
        let store = self.store
        markActivity()
        let started = Date()
        // The caption is drawn as it is generated. Waiting for the whole
        // sentence spends most of a second with a blank screen and then fills
        // it at once; this puts the first English word up almost immediately
        // and lets the rest arrive under it.
        let throttle = PartialThrottle()
        var english = try? await translator.translate(
            arabic,
            context: history,
            onPartial: { text in
                guard throttle.shouldEmit() else { return }
                Task { @MainActor in store.setPending(text) }
            })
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

        markActivity()
        await MainActor.run { _ = store.complete(index: index, text: english) }
        onCaption?(index, english)
    }
}
