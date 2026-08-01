import Foundation

/// Places each slice of a file at the moment a live stream would have
/// delivered it.
///
/// `--file` feeds as fast as it can copy, which is what makes an hour of audio
/// measurable in minutes — and also what makes the measurement unlike a call.
/// Every queue fills at once, so the caps are under a pressure capture never
/// applies and the numbers say more about the feed than about the pipeline.
///
/// Pacing against the start rather than sleeping a fixed amount per slice is
/// the whole of it: per-slice sleeps accumulate every overshoot, so an hour of
/// audio takes longer than an hour and drifts further the longer it runs.
public struct SlicePacer {
    private let sliceSeconds: Double

    public init(sliceSeconds: Double) {
        self.sliceSeconds = sliceSeconds
    }

    /// How long to wait before feeding `index`, given the time since the first
    /// slice. Zero once the feed is already at or past that point, because a
    /// feed that has fallen behind cannot be sent backwards.
    public func secondsToWait(beforeSlice index: Int, elapsed: TimeInterval) -> TimeInterval {
        max(0, Double(index) * sliceSeconds - elapsed)
    }
}
