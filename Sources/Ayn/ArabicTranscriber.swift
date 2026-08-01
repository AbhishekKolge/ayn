import FluidAudio
import Foundation
import AynCore

/// Decodes 16 kHz mono segments into Arabic text with Cohere Transcribe.
///
/// The loaded manager lives for the process. Loading compiles CoreML graphs and
/// takes seconds, so it happens once at launch rather than per session.
public actor ArabicTranscriber: SpeechRecognizer {
    public enum TranscriberError: LocalizedError {
        case notLoaded

        public var errorDescription: String? {
            switch self {
            case .notLoaded:
                return "The speech model is not loaded yet."
            }
        }
    }

    private var manager: CohereTranscribeAsrManager?
    private var promptIDs: [Int] = []

    /// The longest segment to hand the decoder. The manager chunks internally
    /// on energy boundaries, but a segment that fits the model's window in one
    /// piece avoids that split and the latency it adds.
    public private(set) var maxSegmentSamples = AudioSegmenter.sampleRate * 6

    public init() {}

    public func load(progress: @escaping (Double) -> Void) async throws {
        guard manager == nil else { return }

        let directory = try await CohereArtifacts.ensurePresent(progress: progress)
        let manifest = try CohereArtifacts.loadManifest(at: directory)
        let raw = try CohereArtifacts.rawManifest(at: directory)

        promptIDs = CoherePromptTemplate.promptIDs(
            template: raw.promptIDs, idToToken: raw.idToToken)
        // 6s. The cap is a safety net for a speaker who never pauses, not the
        // normal path — the VAD is. At 5s it fired constantly and sliced
        // sentences mid-word, and Cohere given half a clause returns nonsense:
        // "كيف حالك اليوم" came back as "كيف حالك الملك", and a whole sentence
        // as "انا تو يا سلحفاه". Cutting on meaning beats cutting on a timer.
        maxSegmentSamples = min(AudioSegmenter.sampleRate * 6, manifest.maxAudioSamples)

        let loaded = CohereTranscribeAsrManager()
        try await loaded.loadModels(from: directory, computeConfiguration: .aneSmall)
        manager = loaded
    }

    public func transcribe(_ samples: [Float]) async throws -> String {
        guard let manager else { throw TranscriberError.notLoaded }

        let text = try await manager.transcribe(
            audioSamples: samples,
            promptIDs: promptIDs.isEmpty ? nil : promptIDs
        )
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
