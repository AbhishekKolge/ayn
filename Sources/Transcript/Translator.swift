import Foundation
// `HuggingFace` and `Tokenizers` look unused, but the MLXHuggingFace macros
// expand into `HubClient` and `Tokenizers` references at this call site.
import HuggingFace
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers
import TranscriptCore

/// Translates Arabic transcript text to English with a local MLX model.
///
/// The model is loaded once and reused for the process lifetime. Loading is the
/// slow part — several seconds and several GB — so it happens eagerly at
/// launch, never on the first caption.
public actor Translator {
    /// Aya Expanse is Cohere's multilingual model; Arabic is one of its 23
    /// flagship languages, which is what this app needs across Egyptian, Gulf,
    /// Levantine, and Yemeni speakers in one call.
    public static let defaultModelID = "mlx-community/aya-expanse-8b-4bit"

    public enum TranslatorError: LocalizedError {
        case notLoaded

        public var errorDescription: String? {
            switch self {
            case .notLoaded:
                return "The translation model is not loaded yet."
            }
        }
    }

    private let modelID: String
    private var container: ModelContainer?

    public init(modelID: String = Translator.defaultModelID) {
        self.modelID = modelID
    }

    public func load(progress: @Sendable @escaping (Double) -> Void) async throws {
        guard container == nil else { return }
        container = try await LLMModelFactory.shared.loadContainer(
            from: #hubDownloader(),
            using: #huggingFaceTokenizerLoader(),
            configuration: ModelConfiguration(id: modelID)
        ) { downloadProgress in
            progress(downloadProgress.fractionCompleted)
        }
    }

    public func translate(_ arabic: String, context: [TranslationExchange]) async throws -> String {
        guard let container else { throw TranslatorError.notLoaded }

        let messages = TranslationPrompt.messages(arabic: arabic, context: context).map {
            switch $0.role {
            case .system: return Chat.Message.system($0.content)
            case .user: return Chat.Message.user($0.content)
            case .assistant: return Chat.Message.assistant($0.content)
            }
        }
        let limit = TranslationPrompt.maxTokens(forArabic: arabic)

        return try await container.perform { modelContext in
            let input = try await modelContext.processor.prepare(
                input: UserInput(chat: messages))
            // Two `generate` overloads differ only in whether the visitor takes
            // `[Int]` or `Int`, so both the closure parameter and the result
            // type have to be spelled out or the call is ambiguous.
            let result: GenerateResult = try MLXLMCommon.generate(
                input: input,
                parameters: GenerateParameters(maxTokens: limit, temperature: 0),
                context: modelContext
            ) { (_: [Int]) in .more }
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
