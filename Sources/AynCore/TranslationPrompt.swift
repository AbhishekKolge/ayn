import Foundation

/// One previously translated segment, carried forward as rolling context.
public struct TranslationExchange: Equatable, Sendable {
    public let arabic: String
    public let english: String

    public init(arabic: String, english: String) {
        self.arabic = arabic
        self.english = english
    }
}

/// A chat turn, in a form this target can express without importing MLX.
///
/// `Translator` maps these onto `MLXLMCommon.Chat.Message`. Keeping the core
/// representation separate is what lets the prompt logic be tested without
/// pulling several hundred MB of model runtime into the test target.
public struct PromptMessage: Equatable, Sendable {
    public enum Role: String, Sendable {
        case system
        case user
        case assistant
    }

    public let role: Role
    public let content: String

    public init(role: Role, content: String) {
        self.role = role
        self.content = content
    }
}

/// Builds the chat messages and token budget for one translation.
///
/// Pure by design: this is the part of the translator worth testing, and
/// testing it must not require loading several GB of weights.
public enum TranslationPrompt {
    /// How many previous exchanges are replayed as context.
    public static let contextWindow = 2

    /// Shortest output worth allowing, so a one-word utterance is never clipped.
    private static let minTokens = 32
    /// Hard ceiling. A small model fed ASR noise can loop; an uncapped
    /// generation would stall every caption queued behind it.
    private static let maxTokensCeiling = 512
    /// English output runs longer than Arabic source in tokens, so budget above 1:1.
    private static let expansionFactor = 2.5

    public static let systemPrompt = """
        You translate Arabic speech transcripts into English.

        The Arabic may be Modern Standard or any dialect, including Egyptian, \
        Gulf, Levantine, and Yemeni. Translate the meaning, not the words.

        Output only the English translation. Do not transliterate. Do not add \
        notes, explanations, or quotation marks. Do not comment on the source. \
        If a fragment is unintelligible, translate what you can and leave the \
        rest out.
        """

    /// What the translator replies with in place of a translation when the
    /// transcript is not Arabic speech.
    public static let skipSentinel = "<skip>"

    /// `systemPrompt` plus the instruction that produces `skipSentinel`.
    ///
    /// A separate constant rather than a clause folded in unconditionally,
    /// because turning the feature off has to remove the instruction, not merely
    /// ignore its output: a model still told to emit the sentinel would put the
    /// literal text on screen as a caption.
    public static let arabicOnlySystemPrompt = """
        \(systemPrompt)

        Some transcripts are not Arabic speech at all. Reply with exactly \
        \(skipSentinel), and nothing else, in these three cases:

        1. The transcript is another language spelled out in Arabic letters. \
        Read it aloud: if the sounds form English words rather than Arabic \
        ones, it is English. "هاي هاو آر يو" is the English "hi how are you" \
        and must be skipped. So must "أوكيه ليتس ستارت" and "ثانك يو سو متش".
        2. The transcript is written in some other script entirely.
        3. The transcript is only a non-speech sound — laughter, crying, \
        coughing, humming.

        Two things are still Arabic and must be translated normally, never \
        skipped. A sentence that mixes Arabic with whole English words, such as \
        "يعني the deadline is tomorrow". And a sentence using words Arabic has \
        borrowed and made its own, such as كمبيوتر, تلفون, or موبايل.
        """

    /// Whether a translator reply is the sentinel rather than a translation.
    ///
    /// Matched on letters alone, so quotes, case and a trailing full stop do not
    /// smuggle the sentinel onto the screen. The cost is that a one-word
    /// translation that happens to be "skip" is discarded.
    public static func isSkip(_ english: String) -> Bool {
        english.lowercased().filter { $0.isLetter } == "skip"
    }

    /// `foldSystemIntoFirstUser` merges the instructions into the first user
    /// turn instead of emitting a system turn.
    ///
    /// Gemma-family chat templates have no system role. Sending one gets it
    /// silently dropped, and the model then reads the Arabic as conversation
    /// rather than as something to translate — SILMA-9B answered every test
    /// sentence in Arabic instead of translating it.
    public static func messages(
        arabic: String,
        context: [TranslationExchange],
        foldSystemIntoFirstUser: Bool = false,
        arabicOnly: Bool = true
    ) -> [PromptMessage] {
        let instructions = arabicOnly ? arabicOnlySystemPrompt : systemPrompt

        var messages: [PromptMessage] = []
        if !foldSystemIntoFirstUser {
            messages.append(PromptMessage(role: .system, content: instructions))
        }

        var turns: [PromptMessage] = []
        for exchange in context.suffix(contextWindow) {
            turns.append(PromptMessage(role: .user, content: exchange.arabic))
            turns.append(PromptMessage(role: .assistant, content: exchange.english))
        }
        turns.append(PromptMessage(role: .user, content: arabic))

        if foldSystemIntoFirstUser, let first = turns.first {
            turns[0] = PromptMessage(
                role: .user, content: "\(instructions)\n\n\(first.content)")
        }

        messages.append(contentsOf: turns)
        return messages
    }

    public static func maxTokens(forArabic arabic: String) -> Int {
        let words = arabic.split(whereSeparator: { $0.isWhitespace }).count
        let scaled = Int((Double(words) * expansionFactor).rounded())
        return min(max(scaled, minTokens), maxTokensCeiling)
    }
}
