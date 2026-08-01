import Foundation

/// Keeps a hybrid reasoning model's thinking off the screen.
///
/// Qwen3 at this size thinks by default and is asked not to, but the request
/// rides in the chat template and a template that ignores it leaves the
/// reasoning in the output. Left alone it becomes the caption.
///
/// Streaming the translation makes this sharper than it was: a caption drawn
/// as it generates is inspected while it is still a fragment, and a fragment
/// can end in the middle of the very tag this looks for.
public enum ReasoningFilter {
    private static let open = "<think>"
    private static let close = "</think>"

    /// Removes a `<think>` block from a finished generation.
    ///
    /// An unterminated block means the token cap cut it off mid-thought, and
    /// there is no translation to salvage.
    public static func stripped(_ output: String) -> String {
        guard let start = output.range(of: open) else {
            return output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let end = output.range(of: close) else { return "" }

        var remainder = output
        remainder.removeSubrange(start.lowerBound..<end.upperBound)
        return remainder.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The part of a half-generated translation that is safe to draw.
    ///
    /// A partial can end in the middle of a tag — "<thi" — which `stripped`
    /// has no way to recognise and would put on screen as though it were the
    /// caption. Anything still a prefix of "<think>" is held back until the
    /// next chunk decides what it was.
    public static func visiblePrefix(_ output: String) -> String {
        let visible = stripped(output)
        guard let bracket = visible.range(of: "<", options: .backwards) else { return visible }
        guard open.hasPrefix(visible[bracket.lowerBound...]) else { return visible }
        return String(visible[..<bracket.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
