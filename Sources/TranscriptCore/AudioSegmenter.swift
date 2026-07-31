import Foundation

/// Cuts a continuous 16 kHz mono stream into segments at silence boundaries.
///
/// Cohere Transcribe has no incremental decoder, so the only way to produce
/// live text is to decode complete segments and append them. Cutting on silence
/// keeps each decode bounded by `maxSegmentSamples` no matter how long the
/// session runs, and silence is the least damaging place to lose context.
public final class AudioSegmenter {
    public static let sampleRate = 16_000

    /// Absolute floor, below which audio is silence whatever the surroundings.
    ///
    /// Any fixed threshold is wrong somewhere. 0.005 was below the noise floor
    /// of real system audio, so silence was never detected and every segment ran
    /// to the cap — captions ~20s late. 0.04 was still too low for captured
    /// output: measured live, every segment kept hitting the cap. The floor is
    /// now only a backstop; the working threshold tracks the room.
    private static let absoluteSilenceThreshold: Float = 0.01

    /// Silence is judged relative to the quietest recent audio, not an absolute
    /// level, because "quiet" depends on the call, the app, and the output
    /// device. A pause is when the signal returns to near whatever the floor
    /// currently is.
    private static let silenceMultiplier: Float = 2.5
    /// How fast the floor may climb, per 100 ms frame. Deliberately tiny:
    /// sustained speech must not drag the floor up to its own level, or speech
    /// starts reading as silence and nothing ever closes.
    private static let noiseFloorRise: Float = 0.001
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

    /// Running estimate of the background level.
    private var noiseFloor: Float = AudioSegmenter.absoluteSilenceThreshold

    private let onSegment: ([Float]) -> Void

    /// When true, loudness never closes a segment — only `cut()` and the cap do.
    ///
    /// Live audio uses this with a trained VAD driving `cut()`. Energy-based
    /// closing is kept for the file paths, where it is well behaved and covered
    /// by tests, but it does not survive contact with real captured audio.
    private let externalCuts: Bool

    public init(
        maxSegmentSamples: Int = AudioSegmenter.sampleRate * 15,
        externalCuts: Bool = false,
        onSegment: @escaping ([Float]) -> Void
    ) {
        self.externalCuts = externalCuts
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

    /// Closes the current segment now, for a caller that detects utterance
    /// boundaries itself. Emits nothing if there is not enough audio to be
    /// worth decoding.
    public func cut() {
        segment.append(contentsOf: pending)
        pending.removeAll()

        if segment.count >= Self.frameSamples {
            emit()
        } else {
            reset()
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

    /// The level below which a frame counts as silence right now.
    private var silenceThreshold: Float {
        max(Self.absoluteSilenceThreshold, noiseFloor * Self.silenceMultiplier)
    }

    private func consume(_ frame: [Float]) {
        segment.append(contentsOf: frame)

        let level = rms(frame)
        // Down instantly, up by a trickle. Quiet is evidence about the
        // background and can be trusted at once; loud is probably speech, and
        // letting it raise the floor would defeat the detector.
        if level < noiseFloor {
            noiseFloor = level
        } else {
            noiseFloor += (level - noiseFloor) * Self.noiseFloorRise
        }

        if level < silenceThreshold {
            silenceRun += frame.count
        } else {
            silenceRun = 0
            speechSamples += frame.count
        }

        let closedBySilence =
            !externalCuts
            && speechSamples >= Self.minSpeechSamples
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
