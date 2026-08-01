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

/// Which speech model the app runs.
///
/// Cohere is the default because it is the one measured on Arabic here.
/// Nemotron is selected with `AYN_ASR=nemotron`; it decodes incrementally,
/// which takes the decode out of the wait after the speaker stops, but its
/// Arabic comes from NeMo training that leans Modern Standard and it has not
/// been shown to hold dialect the way Cohere does. Compare them with
/// `--transcribe` before trusting one on a call.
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
