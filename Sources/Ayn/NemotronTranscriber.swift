import AVFoundation
import CoreML
import FluidAudio
import Foundation
import AynCore

/// Decodes 16 kHz mono audio into text with Nemotron Speech 3.5, incrementally.
///
/// The reason to have this at all is `appendStreaming`: Nemotron consumes the
/// utterance in 320 ms chunks and keeps a running transcript, so the live
/// preview costs one chunk of work per chunk of audio instead of re-decoding
/// everything said so far on every tick.
///
/// Language is never named. `auto` leaves the decoder to report what it heard,
/// which is what lets `ArabicGate` tell Arabic from English downstream —
/// naming a language here would reproduce the failure that forcing `<|ar|>` on
/// Cohere produced, where English audio came back as fluent invented Arabic.
public actor NemotronTranscriber: StreamingSpeechRecognizer {
    public enum TranscriberError: LocalizedError {
        case notLoaded
        case bufferAllocationFailed

        public var errorDescription: String? {
            switch self {
            case .notLoaded:
                return "The speech model is not loaded yet."
            case .bufferAllocationFailed:
                return "Could not allocate an audio buffer for the speech model."
            }
        }
    }

    private var manager: NemotronStreamingAsrManager?

    /// Matches the Cohere path's cap so the two backends segment identically
    /// and a transcript comparison is a comparison of the models rather than of
    /// two different sets of cut points.
    public private(set) var maxSegmentSamples = AudioSegmenter.sampleRate * 6

    public init() {}

    public func load(progress: @escaping (Double) -> Void) async throws {
        guard manager == nil else { return }

        let directory = try await NemotronArtifacts.ensurePresent(progress: progress)
        let metadata = try NemotronArtifacts.loadMetadata(at: directory)
        if let window = metadata.maxAudioSamples, window > 0 {
            maxSegmentSamples = min(AudioSegmenter.sampleRate * 6, window)
        }

        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine

        let loaded = NemotronStreamingAsrManager(configuration: configuration)
        try await loaded.loadModels(modelDir: directory)

        // The bundle decides whether it takes a runtime prompt at all. One that
        // does not is already language-agnostic, so a failure here is a note,
        // not an error.
        do {
            try await loaded.setTargetLanguage("auto")
        } catch {
            Log.write("nemotron: no runtime language prompt, using the bundle default")
        }

        manager = loaded
    }

    /// Decodes a complete segment in one pass.
    ///
    /// Resets the streaming state, so this and `appendStreaming` are two ways
    /// of using the same model rather than two things to do at once.
    public func transcribe(_ samples: [Float]) async throws -> String {
        guard let manager else { throw TranscriberError.notLoaded }
        let text = try await manager.transcribe(audioBuffer: Self.buffer(samples))
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func appendStreaming(_ samples: [Float]) async throws {
        guard let manager else { throw TranscriberError.notLoaded }
        _ = try await manager.process(audioBuffer: Self.buffer(samples))
    }

    /// Detokenises what has been decoded so far. No inference.
    public func partialTranscript() async -> String {
        guard let manager else { return "" }
        return await manager.getPartialTranscript()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func finishStreaming() async throws -> String {
        guard let manager else { throw TranscriberError.notLoaded }
        let text = try await manager.finish()
        // `finish` drains the audio and the tokens but leaves the encoder and
        // decoder states carrying the last utterance. Clearing them makes each
        // caption independent, which is what the rest of the pipeline assumes
        // and what the Cohere path does by construction.
        await manager.reset()
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func resetStreaming() async {
        await manager?.reset()
    }

    private static func buffer(_ samples: [Float]) throws -> AVAudioPCMBuffer {
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(AudioSegmenter.sampleRate),
                channels: 1,
                interleaved: false
            ),
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(max(samples.count, 1)))
        else {
            throw TranscriberError.bufferAllocationFailed
        }

        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0], !samples.isEmpty {
            samples.withUnsafeBufferPointer { source in
                channel.update(from: source.baseAddress!, count: samples.count)
            }
        }
        return buffer
    }
}
