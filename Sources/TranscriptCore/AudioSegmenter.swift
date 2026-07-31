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
    ///
    /// 0.04, matching the value FluidVoice arrived at for the same job. The
    /// original 0.005 was tuned against synthesised audio and is far below the
    /// noise floor of a real system-audio stream, so silence was never detected
    /// at all: every segment ran to the hard cap instead of closing on a pause,
    /// which put captions ~20s behind the speaker.
    private static let silenceThreshold: Float = 0.04
    /// Loudness is evaluated over 100 ms frames.
    private static let frameSamples = sampleRate / 10
    /// A segment needs this much speech before trailing silence may close it.
    /// Short, because a caption that waits for a full second of speech cannot
    /// keep up with a conversation of brief turns.
    private static let minSpeechSamples = sampleRate * 2 / 5
    /// Silence this long closes a segment that has enough speech. This is paid
    /// on every caption, so it is the single biggest lever on perceived lag.
    private static let trailingSilenceSamples = sampleRate * 2 / 5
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

    /// The audio accumulated since the last cut, for live preview.
    ///
    /// Preview decodes this while the speaker is still going, so text appears
    /// before the pause that ends the utterance. Returns nil until there is
    /// enough speech to be worth decoding — a preview of a throat-clear is
    /// noise on screen and a wasted inference.
    public var openSegment: [Float]? {
        guard speechSamples >= Self.previewMinSpeechSamples else { return nil }
        return segment + pending
    }

    /// Preview needs less speech than a close does, so the first words of a
    /// sentence show up rather than waiting for the whole clause.
    private static let previewMinSpeechSamples = sampleRate * 3 / 10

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
