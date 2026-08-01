import Foundation
import Observation

/// The three rolling caption lines, plus whether a segment is being worked on.
///
/// Segments carry a monotonic index. Decode and translation run on separate
/// queues, so a late arrival is dropped rather than displayed out of order —
/// scrambled captions are worse than a missing one.
@MainActor
@Observable
public final class CaptionStore {
    public static let visibleLines = 3

    public private(set) var lines: [String] = []
    public private(set) var isSegmentInFlight = false

    /// The caption for the segment in flight, while the translator is still
    /// writing it.
    ///
    /// Not a guess. The utterance is over and the Arabic is decoded; this is
    /// the caption itself arriving a few tokens at a time, which is why the HUD
    /// draws it exactly like a settled line. It sits outside `lines` only
    /// because it is not final — appending each partial would scroll three real
    /// captions off screen to show one being typed — and it moves into `lines`
    /// unchanged the moment the last token lands.
    public private(set) var pending: String?

    private var lastAcceptedIndex = -1
    private var outstanding = Set<Int>()

    public init() {}

    /// Sets the caption being written for the segment in flight.
    public func setPending(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        pending = trimmed.isEmpty ? nil : trimmed
    }

    public func clearPending() {
        pending = nil
    }

    public func beginSegment(index: Int) {
        outstanding.insert(index)
        isSegmentInFlight = true
    }

    /// Returns `false` if the segment arrived out of order and was dropped.
    @discardableResult
    public func complete(index: Int, text: String) -> Bool {
        finish(index: index)
        guard index > lastAcceptedIndex else { return false }
        lastAcceptedIndex = index

        // A blank decode still advances ordering — it happened, it just has
        // nothing to show. Appending it would push a real caption off screen.
        // The finished text supersedes whatever was written so far for this
        // utterance, so the pending line goes regardless of whether there is
        // anything to show in its place.
        pending = nil

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        append(trimmed)
        return true
    }

    public func fail(index: Int) {
        finish(index: index)
        pending = nil
        guard index > lastAcceptedIndex else { return }
        lastAcceptedIndex = index
        append("⚠")
    }

    public func clear() {
        pending = nil
        lines.removeAll()
        outstanding.removeAll()
        isSegmentInFlight = false
        lastAcceptedIndex = -1
    }

    private func finish(index: Int) {
        outstanding.remove(index)
        isSegmentInFlight = !outstanding.isEmpty
    }

    private func append(_ line: String) {
        lines.append(line)
        if lines.count > Self.visibleLines {
            lines.removeFirst(lines.count - Self.visibleLines)
        }
    }
}
