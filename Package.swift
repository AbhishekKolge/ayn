// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Ayn",
    // `.v15` is only spelled that way from tools-version 6.0. The string form
    // is what FluidVoice uses to name macOS 15 from a 5.9 manifest.
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "Ayn", targets: ["Ayn"])
    ],
    dependencies: [
        // The LLM libraries moved out of mlx-swift-examples into their own
        // package; that repo now ships only MLXMNIST and StableDiffusion. Its
        // last release carrying MLXLLM also capped swift-transformers below
        // 1.1, which FluidAudio (1.3+) cannot coexist with — mlx-swift-lm
        // drops that dependency entirely, so this move fixes both problems.
        .package(url: "https://github.com/ml-explore/mlx-swift-lm.git", exact: "3.31.4"),
        // Declared directly, at the version mlx-swift-lm already resolves to,
        // only so `MLX.Memory` is importable: the buffer pool defaults to a
        // limit of the whole machine and has to be capped for a process that
        // runs for hours. Nothing else here uses MLX below the LM layer.
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.31.6"),
        // The `#hubDownloader()` / `#huggingFaceTokenizerLoader()` macros expand
        // into references to `HubClient` and `Tokenizers`, so both have to be
        // visible at the call site — which means declaring them directly rather
        // than inheriting them transitively.
        .package(url: "https://github.com/huggingface/swift-huggingface.git", exact: "0.9.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.3"),
        // `CohereTranscribeAsrManager` exists only in this fork. Pinned to the
        // SHA that FluidVoice's own Package.resolved records for branch
        // `B/cohere-coreml-asr` — a branch reference would let it move under us.
        .package(
            url: "https://github.com/altic-dev/FluidAudio.git",
            revision: "edee7154e66d2196be896580c6c26ff81c2c528e"
        ),
    ],
    targets: [
        // Foundation only. Keeping the tested logic free of FluidAudio, MLX,
        // and AppKit is what makes `swift test` compile in seconds instead of
        // triggering a CoreML build.
        .target(name: "AynCore"),
        .executableTarget(
            name: "Ayn",
            dependencies: [
                "AynCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                // Supplies the `#hubDownloader()` / `#huggingFaceTokenizerLoader()`
                // macros that `loadContainer` now requires.
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        .testTarget(name: "AynCoreTests", dependencies: ["AynCore"]),
    ]
)
