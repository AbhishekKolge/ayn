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
    /// SILMA-9B, an Arabic-specialised gemma2 model, converted to 4-bit locally.
    ///
    /// Chosen over Qwen3 8B on a dialect benchmark it won outright: it keeps the
    /// intensifier in Gulf "حار مرة", renders Yemeni "متى بتجي عندنا" as "coming
    /// to us" rather than "coming over", and — the one that decides it — reads
    /// "انتظرك من ساعة" as "I've been waiting for you for an hour" where Qwen
    /// inverted it into the command "Wait for an hour". Costs ~1.1 s per caption
    /// against Qwen's ~0.9 s.
    ///
    /// Also considered: 14B Qwen pages on a 16 GB machine (first translation
    /// swung 35–112 s across identical runs), 4B mistranslates person, and the
    /// entire Cohere family — Aya Expanse, Command R7B — fails to load.
    /// SILMA-9B is better Arabic but does not fit. Measured on this machine
    /// with a browser and an editor open: 4.9 GB of weights plus the ASR pushed
    /// swap to 7.4 GB of 8 GB and free memory to 25%, so macOS evicted the
    /// weights between utterances and every caption paid ~15 s to fault them
    /// back. A model that stays resident beats a better model that does not.
    public static let defaultModelID = fallbackModelID

    /// 4B at ~2.3 GB, chosen for residency rather than quality. 8B is 4.7 GB and
    /// SILMA 4.9 GB; neither stays in memory on a 16 GB machine with a browser
    /// open, and a model that has to be paged back in costs ~15 s per caption.
    public static let fallbackModelID = "mlx-community/Qwen3-4B-Instruct-2507-4bit"

    private static var localSILMAPath: String? {
        let path = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Transcript/SILMA-9B-4bit", isDirectory: true)
        let manifest = path.appendingPathComponent("config.json")
        return FileManager.default.fileExists(atPath: manifest.path) ? path.path : nil
    }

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

    /// Gemma-family chat templates have no system role, so the instructions have
    /// to ride along in the first user turn. Matched on the model name because
    /// the template is not inspectable before the model is loaded.
    private var foldsSystemPrompt: Bool {
        let name = modelID.lowercased()
        return name.contains("gemma") || name.contains("silma") || name.contains("fanar")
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

        let messages = TranslationPrompt.messages(
            arabic: arabic,
            context: context,
            foldSystemIntoFirstUser: foldsSystemPrompt
        ).map {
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
