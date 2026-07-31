import Foundation

/// Forces the Cohere decoder's prompt to Arabic.
///
/// The manifest ships a prompt template as token ids, one of which selects the
/// language. Substitution has to be token-aware: replace only ids that name a
/// language, leave control tokens alone.
public enum CoherePromptTemplate {
    public static let arabicToken = "<|ar|>"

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

        // Without an Arabic token there is nothing valid to substitute, and
        // guessing would corrupt the prompt.
        guard let arabicID = tokenToID[arabicToken] else { return template }

        let languageIDs = Set(languageTokens.compactMap { tokenToID[$0] })
        return template.map { languageIDs.contains($0) ? arabicID : $0 }
    }
}
