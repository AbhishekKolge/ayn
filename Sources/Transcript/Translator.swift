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
    /// Aya Expanse was the intended model — Cohere's own multilingual model,
    /// with Arabic among its flagship languages. It does not load: the only
    /// 4-bit MLX conversion has no LayerNorm biases where mlx-swift-lm's
    /// `CohereModel` expects them, and Command R7B fails earlier still with
    /// "Unsupported model type: cohere2". The whole Cohere family is out on
    /// this runtime.
    ///
    /// Qwen3 8B, chosen by measurement against 4B and 14B on the same fixture.
    ///
    /// 14B does not fit. With the ASR resident it pushes a 16 GB machine into
    /// paging, and the symptom is not subtle: the first decode took 14 s and the
    /// first translation 52 s, varying between 35 s and 112 s across identical
    /// runs. Steady state was fine, which is what makes it a trap.
    ///
    /// 4B fits easily and is fastest, but mistranslates: it renders a
    /// second-person `shuft` as first person, and turns "see you there, God
    /// willing" into "may God grant it to you".
    ///
    /// 8B gets that line right, runs faster than real time end to end, and
    /// leaves headroom. Arabic-native models (SILMA-9B, Fanar-1-9B, both gemma2;
    /// ALLaM-7B, llama) would likely be better still, but none ship a 4-bit MLX
    /// conversion.
    public static let defaultModelID = "mlx-community/Qwen3-8B-4bit"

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

        // A leading slash or tilde means a locally converted model rather than a
        // Hub repository — the two take different `ModelConfiguration` inits.
        let configuration: ModelConfiguration
        if modelID.hasPrefix("/") || modelID.hasPrefix("~") {
            configuration = ModelConfiguration(
                directory: URL(fileURLWithPath: (modelID as NSString).expandingTildeInPath))
        } else {
            configuration = ModelConfiguration(id: modelID)
        }

        container = try await LLMModelFactory.shared.loadContainer(
            from: #hubDownloader(),
            using: #huggingFaceTokenizerLoader(),
            configuration: configuration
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
                input: UserInput(
                    chat: messages,
                    // Qwen3 at this size is a hybrid reasoning model and thinks
                    // by default: it spends the whole token budget narrating its
                    // approach and never reaches the translation. The flag
                    // reaches the chat template; templates without it ignore it.
                    additionalContext: ["enable_thinking": false]
                ))
            // Two `generate` overloads differ only in whether the visitor takes
            // `[Int]` or `Int`, so both the closure parameter and the result
            // type have to be spelled out or the call is ambiguous.
            let result: GenerateResult = try MLXLMCommon.generate(
                input: input,
                parameters: GenerateParameters(maxTokens: limit, temperature: 0),
                context: modelContext
            ) { (_: [Int]) in .more }
            return Self.stripReasoning(result.output)
        }
    }

    /// Removes a `<think>` block if one survives `enable_thinking: false`.
    ///
    /// A hybrid model that ignores the flag would otherwise put its reasoning
    /// on screen as the caption. An unterminated block means the token cap cut
    /// it off mid-thought, and there is no translation to salvage.
    static func stripReasoning(_ output: String) -> String {
        guard let start = output.range(of: "<think>") else {
            return output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let end = output.range(of: "</think>") else { return "" }

        var remainder = output
        remainder.removeSubrange(start.lowerBound..<end.upperBound)
        return remainder.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
