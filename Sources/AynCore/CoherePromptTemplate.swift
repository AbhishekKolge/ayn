import Foundation

/// Lets the Cohere decoder name the language it actually heard.
///
/// The manifest ships a prompt template as token ids, two of which select a
/// language. Substitution has to be token-aware: replace only ids that name a
/// language, leave control tokens alone.
///
/// Those slots used to be forced to `<|ar|>`. That does not bias the decoder
/// towards Arabic, it *asserts* the audio is Arabic — and measured on English
/// speech it invents fluent, grammatical Arabic to satisfy the assertion. "I
/// think the deadline is tomorrow, we should talk to the client first" came
/// back as "اعتقد ان الوقت يوميا ساختاره ولكن يمكنك ان تتحدث معه", which
/// nothing downstream can distinguish from a real sentence. Asking instead
/// makes English arrive as English, which `ArabicGate` can then drop.
///
/// Arabic costs nothing: across three FLEURS ar_eg clips the two prompts agree
/// except for one letter of one proper noun.
public enum CoherePromptTemplate {
    /// The manifest's "language unknown" token — transcribe what was spoken
    /// rather than what the prompt claims was spoken.
    public static let autoDetectToken = "<|unklang|>"

    /// The languages the Cohere Transcribe model recognises. Only used to tell
    /// a language slot apart from a control token.
    public static let languageTokens = [
        "<|ar|>", "<|de|>", "<|el|>", "<|en|>", "<|es|>", "<|fr|>", "<|it|>",
        "<|ja|>", "<|ko|>", "<|nl|>", "<|pl|>", "<|pt|>", "<|vi|>", "<|zh|>",
    ]

    /// `idToToken` is the manifest's `id_to_token` array: position is the id.
    public static func promptIDs(template: [Int], idToToken: [String]) -> [Int] {
        guard !template.isEmpty else { return [] }

        var tokenToID: [String: Int] = [:]
        for (id, token) in idToToken.enumerated() {
            tokenToID[token] = id
        }

        // Without the auto-detect token there is nothing valid to substitute,
        // and guessing would corrupt the prompt.
        guard let autoDetectID = tokenToID[autoDetectToken] else { return template }

        let languageIDs = Set(languageTokens.compactMap { tokenToID[$0] })
        return template.map { languageIDs.contains($0) ? autoDetectID : $0 }
    }
}
