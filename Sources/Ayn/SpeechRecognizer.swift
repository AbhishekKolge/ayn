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
/// Cohere has no incremental decoder, so the live preview under it has to
/// re-decode the whole open segment on every tick: the work to show a 6 s
/// utterance grows with the square of its length, and the decode it queues
/// behind is the settled caption everyone is actually waiting for. A streaming
/// model consumes each chunk once and hands back the transcript so far for
/// nothing, which is what this protocol exists to let the pipeline use.
public protocol StreamingSpeechRecognizer: SpeechRecognizer {
    /// Feeds audio to the running decode. Cheap and incremental: cost tracks
    /// the samples handed over, not the utterance so far.
    func appendStreaming(_ samples: [Float]) async throws

    /// The transcript so far, without ending the utterance. No inference — the
    /// tokens are already decoded, this only detokenises them.
    func partialTranscript() async -> String

    /// Ends the utterance and returns its final transcript, leaving the
    /// recogniser ready for the next one.
    func finishStreaming() async throws -> String

    /// Abandons the utterance in progress without decoding it.
    func resetStreaming() async
}

/// Which speech model the app runs.
///
/// Cohere is the default because it is the one measured on Arabic here.
/// Nemotron is selected with `AYN_ASR=nemotron`; it decodes incrementally,
/// which removes the preview's re-decode entirely, but its Arabic comes from
/// NeMo training that leans Modern Standard and it has not been shown to hold
/// dialect the way Cohere does. Compare them with `--transcribe` before
/// trusting one on a call.
public enum SpeechBackend: String, CaseIterable {
    case cohere
    case nemotron

    public static var selected: SpeechBackend {
        let raw = ProcessInfo.processInfo.environment["AYN_ASR"]?.lowercased() ?? ""
        return SpeechBackend(rawValue: raw) ?? .cohere
    }

    public func makeRecognizer() -> any SpeechRecognizer {
        switch self {
        case .cohere: return ArabicTranscriber()
        case .nemotron: return NemotronTranscriber()
        }
    }
}
