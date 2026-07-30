import Foundation

/// Cuts a continuous 16 kHz mono stream into segments at silence boundaries.
///
/// Cohere Transcribe has no incremental decoder, so the only way to produce
/// live text is to decode complete segments and append them. Cutting on silence
/// keeps each decode bounded by `maxSegmentSamples` no matter how long the
/// session runs, and silence is the least damaging place to lose context.
public final class AudioSegmenter {
    public static let sampleRate = 16_000

    /// Frames quieter than this count as silence.
    private static let silenceThreshold: Float = 0.005
    /// Loudness is evaluated over 100 ms frames.
    private static let frameSamples = sampleRate / 10
    /// A segment needs this much speech before trailing silence may close it.
    private static let minSpeechSamples = sampleRate
    /// Silence this long closes a segment that has enough speech.
    private static let trailingSilenceSamples = sampleRate * 6 / 10
    /// `flush` emits an open segment only if it holds at least this much speech.
    private static let flushMinSpeechSamples = sampleRate * 3 / 10

    /// Segments never exceed this. The Cohere CoreML graph takes a fixed audio
    /// window, so the caller derives this from `max_audio_samples` in the model
    /// manifest rather than assuming 15 s.
    private let maxSegmentSamples: Int

    private var pending: [Float] = []
    private var segment: [Float] = []
    private var speechSamples = 0
    private var silenceRun = 0

    private let onSegment: ([Float]) -> Void

    public init(
        maxSegmentSamples: Int = AudioSegmenter.sampleRate * 15,
        onSegment: @escaping ([Float]) -> Void
    ) {
        // Audio arrives a whole frame at a time, so a cap below one frame could
        // never be reached and the segment would grow without bound.
        self.maxSegmentSamples = max(maxSegmentSamples, Self.frameSamples)
        self.onSegment = onSegment
    }

    public func append(_ samples: [Float]) {
        pending.append(contentsOf: samples)

        while pending.count >= Self.frameSamples {
            let frame = Array(pending.prefix(Self.frameSamples))
            pending.removeFirst(Self.frameSamples)
            consume(frame)
        }
    }

    /// Closes any open segment. Called when a recording stops.
    public func flush() {
        segment.append(contentsOf: pending)
        pending.removeAll()

        if speechSamples >= Self.flushMinSpeechSamples {
            emit()
        } else {
            reset()
        }
    }

    private func consume(_ frame: [Float]) {
        segment.append(contentsOf: frame)

        if rms(frame) < Self.silenceThreshold {
            silenceRun += frame.count
        } else {
            silenceRun = 0
            speechSamples += frame.count
        }

        let closedBySilence =
            speechSamples >= Self.minSpeechSamples
            && silenceRun >= Self.trailingSilenceSamples
        let closedByCap = segment.count >= maxSegmentSamples

        guard closedBySilence || closedByCap else { return }

        // A capped segment holding no speech at all is dead air; drop it rather
        // than paying for a decode that returns nothing.
        if speechSamples > 0 {
            emit()
        } else {
            reset()
        }
    }

    private func emit() {
        onSegment(segment)
        reset()
    }

    private func reset() {
        segment.removeAll()
        speechSamples = 0
        silenceRun = 0
    }

    private func rms(_ frame: [Float]) -> Float {
        guard !frame.isEmpty else { return 0 }
        let sum = frame.reduce(Float(0)) { $0 + $1 * $1 }
        return (sum / Float(frame.count)).squareRoot()
    }
}
