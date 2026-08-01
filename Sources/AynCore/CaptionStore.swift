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

    /// Provisional text for the sentence still being spoken.
    ///
    /// Shown below the settled lines and replaced as more audio arrives, then
    /// cleared when the real caption for that utterance lands. It is guesswork
    /// by construction — the speaker has not finished — so it is never written
    /// into `lines`, where it would scroll a finished caption off screen.
    public private(set) var preview: String?

    /// True when `preview` holds a settled caption being generated rather than
    /// a guess at a sentence still being spoken.
    ///
    /// Both arrive here because both are text that is about to be replaced, and
    /// both belong in the same place on screen. They are told apart only so the
    /// HUD can draw them differently: a guess is dimmed to say it will change,
    /// while a caption that is merely still arriving is the caption, and
    /// styling it as provisional would make every one of them flash as it
    /// settled.
    public private(set) var isPreviewSettling = false

    private var lastAcceptedIndex = -1
    private var outstanding = Set<Int>()

    public init() {}

    /// Sets the provisional text for the sentence in progress.
    public func setPreview(_ text: String, settling: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        preview = trimmed.isEmpty ? nil : trimmed
        isPreviewSettling = preview == nil ? false : settling
    }

    public func clearPreview() {
        preview = nil
        isPreviewSettling = false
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
        // The settled caption supersedes whatever the preview guessed for this
        // utterance, so it goes regardless of whether there is text to show.
        preview = nil
        isPreviewSettling = false

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        append(trimmed)
        return true
    }

    public func fail(index: Int) {
        finish(index: index)
        preview = nil
        isPreviewSettling = false
        guard index > lastAcceptedIndex else { return }
        lastAcceptedIndex = index
        append("⚠")
    }

    public func clear() {
        preview = nil
        isPreviewSettling = false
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
