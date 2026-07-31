import FluidAudio
import Foundation
import TranscriptCore

/// Decodes 16 kHz mono segments into Arabic text with Cohere Transcribe.
///
/// The loaded manager lives for the process. Loading compiles CoreML graphs and
/// takes seconds, so it happens once at launch rather than per session.
public actor ArabicTranscriber {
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
    public private(set) var maxSegmentSamples = AudioSegmenter.sampleRate * 5

    public init() {}

    public func load(progress: @escaping (Double) -> Void) async throws {
        guard manager == nil else { return }

        let directory = try await CohereArtifacts.ensurePresent(progress: progress)
        let manifest = try CohereArtifacts.loadManifest(at: directory)
        let raw = try CohereArtifacts.rawManifest(at: directory)

        promptIDs = CoherePromptTemplate.promptIDs(
            template: raw.promptIDs, idToToken: raw.idToToken)
        // 5s, not the model's 35s window. The cap is what bounds worst-case
        // lag when a speaker never pauses, and a caption 35s behind the talker
        // is useless no matter how accurate.
        maxSegmentSamples = min(AudioSegmenter.sampleRate * 5, manifest.maxAudioSamples)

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
