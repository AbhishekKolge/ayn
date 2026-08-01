import Foundation

/// Decides whether a decoded segment is Arabic speech worth captioning.
///
/// A character test can only work because `CoherePromptTemplate` asks the
/// decoder which language it heard rather than naming one for it. English
/// therefore comes back as English, in Latin script, where this gate can see
/// it. Under the old forced-`<|ar|>` prompt it came back as invented Arabic
/// that no filter could tell from speech.
///
/// Three things are rejected: output carrying no Arabic, written laughter, and
/// decoder loops.
public enum ArabicGate {
    public enum Verdict: Equatable {
        case keep
        case drop
    }

    /// The letters written laughter is built from, Arabic and Latin together.
    /// A token drawn only from these and repeating inside itself is a noise
    /// rather than a word.
    private static let laughterAlphabet: Set<Character> = [
        "ه", "ا", "خ", "ح", "ي", "h", "a", "e", "o", "i", "m", "u",
    ]

    /// Shortest run of Arabic letters worth captioning. Two, because "لا" is a
    /// complete answer and a floor of three would throw it away.
    private static let minimumArabicLetters = 2

    /// How many times one token has to repeat before it reads as a decoder loop
    /// rather than as speech.
    private static let loopRepetitions = 4

    public static func verdict(for text: String) -> Verdict {
        let stripped = removingBracketedTags(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = stripped.split { !$0.isLetter }
        guard !tokens.isEmpty else { return .drop }

        // Only an entirely wordless segment is worthless. A laugh in front of a
        // sentence is still a sentence.
        if tokens.allSatisfy(isNoise) { return .drop }

        if tokens.count >= loopRepetitions, Set(tokens.map { $0.lowercased() }).count == 1 {
            return .drop
        }

        // The whole of the language test. Presence, not proportion: Arabic calls
        // code-switch constantly, and dropping a mixed sentence would lose the
        // Arabic in it.
        let arabicLetters = stripped.unicodeScalars.filter(isArabicLetter).count
        return arabicLetters >= minimumArabicLetters ? .keep : .drop
    }

    /// Removes `(laughs)`, `[Laughter]`, `<cough>` and the like.
    ///
    /// These arrive as ordinary text. The model's own `<|...|>` control tokens
    /// never do — FluidAudio's `decodeTokens` discards every `<...>` token
    /// before the transcript reaches this app.
    private static func removingBracketedTags(_ text: String) -> String {
        var result = ""
        var depth = 0
        for character in text {
            if "([<".contains(character) {
                depth += 1
            } else if ")]>".contains(character) {
                depth = max(0, depth - 1)
            } else if depth == 0 {
                result.append(character)
            }
        }
        return result
    }

    /// Written laughter, and nothing else.
    ///
    /// Three conditions together, because any two of them catch real words:
    /// every letter from the laughter alphabet (so "بابا" survives), at most two
    /// distinct letters (so "هيا" survives), and at least one of them repeating
    /// (so "يا" and "ها" survive).
    private static func isNoise(_ token: Substring) -> Bool {
        let lowered = token.lowercased()
        guard lowered.count >= 2, lowered.allSatisfy(laughterAlphabet.contains) else {
            return false
        }
        let distinct = Set(lowered)
        return distinct.count <= 2 && distinct.count < lowered.count
    }

    /// Arabic script, letters only — the Arabic-Indic digits sit in the same
    /// block and must not count as evidence of Arabic speech.
    private static func isArabicLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0600...0x06FF,  // Arabic
            0x0750...0x077F,  // Arabic Supplement
            0x08A0...0x08FF,  // Arabic Extended-A
            0xFB50...0xFDFF,  // Presentation Forms-A
            0xFE70...0xFEFF:  // Presentation Forms-B
            return CharacterSet.letters.contains(scalar)
        default:
            return false
        }
    }
}
