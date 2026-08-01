import Foundation

/// What the caption pipeline needs from a speech model.
///
/// Two conform: `ArabicTranscriber`, wrapping Cohere Transcribe, and
/// `NemotronTranscriber`, wrapping Nemotron Speech 3.5. Both are actors
/// because both wrap one CoreML pipeline with mutable decoder state, and a
/// second concurrent decode through it returns nonsense.
public protocol SpeechRecognizer: Actor {
    func load(progress: @escaping (Double) -> Void) async throws

    /// Decodes one complete segment. The whole segment, from silence to
    /// silence — these models are not sentence-continuation engines and half a
    /// clause comes back as invented words.
    func transcribe(_ samples: [Float]) async throws -> String

    /// The longest segment this model's graph accepts, which is what the
    /// segmenter uses as its cap.
    var maxSegmentSamples: Int { get }
}

/// A recogniser that decodes while the speaker is still talking.
///
/// Cohere has no incremental decoder, so a cut under it pays for the whole
/// utterance at once — 0.4-0.8 s of decode after the speaker has already
/// stopped, on top of the translation. A streaming model consumes each chunk as
/// the audio arrives, so the cut only asks for what is already decoded and the
/// caption starts translating almost immediately. The work is the same; it
/// happens during the sentence instead of after it.
public protocol StreamingSpeechRecognizer: SpeechRecognizer {
    /// Feeds audio to the running decode. Cheap and incremental: cost tracks
    /// the samples handed over, not the utterance so far.
    func appendStreaming(_ samples: [Float]) async throws

    /// Ends the utterance and returns its final transcript, leaving the
    /// recogniser ready for the next one.
    func finishStreaming() async throws -> String

    /// Abandons the utterance in progress without decoding it.
    func resetStreaming() async
}

/// What the caption pipeline needs from a translation model.
///
/// `Translator` conforms, wrapping a local MLX model. It is a protocol for the
/// same reason the recogniser is one: the pipeline's own behaviour — its
/// ordering, its queue caps, what it does with a segment it drops — is
/// testable, and linking MLX to test it is not.
public protocol Translating: Actor {
    func load(progress: @Sendable @escaping (Double) -> Void) async throws

    /// Translates one segment. `context` is the recent exchanges the model is
    /// given to keep pronouns and tense consistent across captions.
    ///
    /// `onPartial` receives the generation as it arrives, so a caption can be
    /// drawn while it is still being written rather than after it is finished.
    func translate(
        _ arabic: String,
        context: [TranslationExchange],
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String
}

extension Translating {
    /// The common case: nothing is watching the generation arrive.
    ///
    /// A protocol requirement cannot carry a default argument, and the two
    /// callers that do not stream — the warm-up and the retry — would otherwise
    /// both have to say `onPartial: nil` to say nothing.
    public func translate(_ arabic: String, context: [TranslationExchange]) async throws -> String {
        try await translate(arabic, context: context, onPartial: nil)
    }
}

/// What the caption pipeline needs from a voice activity detector.
///
/// `SpeechDetector` conforms, wrapping Silero VAD. The pipeline asks it where
/// an utterance ends and does nothing else with it, which is a small enough
/// surface to stand in for.
public protocol VoiceActivityDetecting: Actor {
    func load(progress: @escaping (Double) -> Void) async throws

    /// Whether this buffer completes an utterance.
    func process(_ samples: [Float]) async -> Bool

    /// Forgets the utterance in progress, for a session that is starting.
    func reset() async
}
