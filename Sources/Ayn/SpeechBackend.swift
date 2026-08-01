import AynCore
import Foundation

/// Which speech model the app runs.
///
/// Cohere is the default because it is the one measured on Arabic here.
/// Nemotron is selected with `AYN_ASR=nemotron`; it decodes incrementally,
/// which takes the decode out of the wait after the speaker stops, but its
/// Arabic comes from NeMo training that leans Modern Standard and it has not
/// been shown to hold dialect the way Cohere does. Compare them with
/// `--transcribe` before trusting one on a call.
///
/// Lives here rather than beside the protocol it returns: the protocol is what
/// the pipeline needs, and this is what binds it to two models that each drag
/// in CoreML.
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
