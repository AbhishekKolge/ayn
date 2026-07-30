// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Transcript",
    // `.v15` is only spelled that way from tools-version 6.0. The string form
    // is what FluidVoice uses to name macOS 15 from a 5.9 manifest.
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "Transcript", targets: ["Transcript"])
    ],
    dependencies: [
        // Pinned exactly. A range would let the generation API shift under us,
        // and it has changed shape more than once.
        .package(url: "https://github.com/ml-explore/mlx-swift-examples.git", exact: "2.29.1")
    ],
    targets: [
        // Foundation only. Keeping the tested logic free of FluidAudio, MLX,
        // and AppKit is what makes `swift test` compile in seconds instead of
        // triggering a CoreML build.
        .target(name: "TranscriptCore"),
        .executableTarget(
            name: "Transcript",
            dependencies: [
                "TranscriptCore",
                .product(name: "MLXLLM", package: "mlx-swift-examples"),
                .product(name: "MLXLMCommon", package: "mlx-swift-examples"),
            ]
        ),
        .testTarget(name: "TranscriptCoreTests", dependencies: ["TranscriptCore"]),
    ]
)
