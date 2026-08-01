import FluidAudio
import Foundation
import AynCore

/// Decides where an utterance ends, using Silero VAD.
///
/// Three energy-based attempts failed before this. A fixed threshold of 0.005
/// sat below the noise floor so nothing ever closed; 0.04 still never closed on
/// captured system audio; and a floor that adapts to the background cannot rise
/// fast enough to follow a real stream without also rising to meet speech. The
/// underlying problem is that loudness does not distinguish speech from a busy
/// room, and no constant makes it. A trained detector does.
public actor SpeechDetector: VoiceActivityDetecting {
    public enum DetectorError: LocalizedError {
        case notLoaded

        public var errorDescription: String? {
            switch self {
            case .notLoaded: return "The speech detector is not loaded yet."
            }
        }
    }

    /// Silero consumes fixed 4096-sample windows, so audio is buffered up to
    /// that boundary rather than passed straight through.
    private static let chunkSamples = 4096

    private var manager: VadManager?
    private var state: VadStreamState?
    private var pending: [Float] = []

    /// How long a pause has to be before it ends an utterance. The single
    /// biggest lever on caption lag, paid once per caption.
    private let segmentation = VadSegmentationConfig(
        minSpeechDuration: 0.15,
        minSilenceDuration: 0.20
    )

    public init() {}

    public func load(progress: @escaping (Double) -> Void) async throws {
        guard manager == nil else { return }
        progress(0)
        let loaded = try await VadManager()
        state = await loaded.makeStreamState()
        manager = loaded
        progress(1.0)
    }

    /// Feeds audio and reports whether an utterance ended inside it.

    public func process(_ samples: [Float]) async -> Bool {
        guard let manager, var state else {
            Log.write("VAD: not loaded, cannot detect utterance ends")
            return false
        }

        pending.append(contentsOf: samples)
        var endedUtterance = false

        while pending.count >= Self.chunkSamples {
            let chunk = Array(pending.prefix(Self.chunkSamples))
            pending.removeFirst(Self.chunkSamples)

            guard
                let result = try? await manager.processStreamingChunk(
                    chunk, state: state, config: segmentation)
            else { continue }

            state = result.state
            if result.event?.isEnd == true {
                endedUtterance = true
            }
        }

        self.state = state
        return endedUtterance
    }

    /// Clears state between sessions so a new call does not inherit the last
    /// one's half-finished utterance.
    public func reset() async {
        pending.removeAll()
        if let manager {
            state = await manager.makeStreamState()
        }
    }
}
