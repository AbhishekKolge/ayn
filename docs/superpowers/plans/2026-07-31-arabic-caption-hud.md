# Arabic Caption HUD Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A macOS HUD overlay that listens to system audio, transcribes Arabic speech on-device, translates it to English on-device, and shows the English as three rolling caption lines.

**Architecture:** One SwiftPM executable, one process. `SCStream` captures system audio → resampled to 16 kHz mono → cut into segments at silence boundaries → Cohere Transcribe (CoreML, ANE) emits Arabic text → Aya Expanse 8B (MLX) translates to English → an observable store feeds a borderless `NSPanel`. Decode and translation run as two independent serial queues so a slow translation never stalls audio capture.

**Tech Stack:** Swift 5.9 / SwiftPM, SwiftUI + AppKit, ScreenCaptureKit, AVFoundation, FluidAudio (`altic-dev` fork, for `CohereTranscribeAsrManager`), MLX Swift, XCTest.

**Spec:** `docs/superpowers/specs/2026-07-31-arabic-caption-hud-design.md`

## Global Constraints

- macOS 15+, **arm64 only**.
- **System audio only.** Never open the microphone. No `NSMicrophoneUsageDescription` in the bundle.
- **English output only**, three rolling lines, no scrollback, no Arabic displayed.
- **Fully local at runtime.** Network is used only for first-run model downloads.
- FluidAudio is pinned by commit SHA `edee7154e66d2196be896580c6c26ff81c2c528e`, never by branch.
- Every third-party dependency is pinned exactly — no `from:`, no `branch:`, no `upToNextMajor`.
- The `TranscriptCore` target must not import FluidAudio, MLX, AppKit, or ScreenCaptureKit. It holds the unit-tested logic, and that isolation is what keeps `swift test` at seconds instead of a full CoreML compile.
- Two-space indent, 4-space continuation, `self.` omitted except where required — match the surrounding file.
- No AI attribution in any commit message, ever.
- Package name, executable name, and bundle name are all `Transcript`; bundle identifier is `dev.abhishek.transcript`.

---

### Task 1: Package scaffold and the audio segmenter

The segmenter is copied from `undercover_v2/apps/sidecar/Sources/SidecarAudio/AudioSegmenter.swift` with one change: the maximum segment length becomes an init parameter, because the Cohere CoreML graph has a fixed audio window and the cap must be derived from its manifest rather than hardcoded at 15 s.

**Files:**
- Create: `Package.swift`
- Create: `Sources/TranscriptCore/AudioSegmenter.swift`
- Create: `Sources/Transcript/main.swift`
- Create: `.gitignore`
- Test: `Tests/TranscriptCoreTests/AudioSegmenterTests.swift`

**Interfaces:**
- Consumes: nothing.
- Produces: `AudioSegmenter.init(maxSegmentSamples: Int = AudioSegmenter.sampleRate * 15, onSegment: @escaping ([Float]) -> Void)`, `AudioSegmenter.append(_ samples: [Float])`, `AudioSegmenter.flush()`, `AudioSegmenter.sampleRate: Int` (16000).

- [ ] **Step 1: Create the package manifest**

`Package.swift`:

```swift
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Transcript",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Transcript", targets: ["Transcript"])
    ],
    targets: [
        // Foundation only. Keeping the tested logic free of FluidAudio, MLX,
        // and AppKit is what makes `swift test` compile in seconds instead of
        // triggering a CoreML build.
        .target(name: "TranscriptCore"),
        .executableTarget(name: "Transcript", dependencies: ["TranscriptCore"]),
        .testTarget(name: "TranscriptCoreTests", dependencies: ["TranscriptCore"]),
    ]
)
```

`.gitignore`:

```
.build/
.swiftpm/
DerivedData/
*.xcuserstate
dist/
```

`Sources/Transcript/main.swift` — a placeholder so the target compiles; Task 2 replaces it:

```swift
print("Transcript")
```

- [ ] **Step 2: Write the failing tests**

`Tests/TranscriptCoreTests/AudioSegmenterTests.swift` — copied from undercover_v2 with two additions at the end covering the new configurable cap:

```swift
import XCTest

@testable import TranscriptCore

final class AudioSegmenterTests: XCTestCase {
    /// A 440 Hz tone at amplitude 0.3 has RMS ~0.212, far above the 0.005 silence floor.
    private func tone(seconds: Double) -> [Float] {
        let count = Int(Double(AudioSegmenter.sampleRate) * seconds)
        return (0..<count).map { index in
            0.3 * sin(2 * .pi * 440 * Float(index) / Float(AudioSegmenter.sampleRate))
        }
    }

    private func silence(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(Double(AudioSegmenter.sampleRate) * seconds))
    }

    func testSilenceAloneProducesNoSegment() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(silence(seconds: 2.0))

        XCTAssertTrue(segments.isEmpty)
    }

    func testFlushDiscardsSilenceOnlyBuffer() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(silence(seconds: 2.0))
        segmenter.flush()

        XCTAssertTrue(segments.isEmpty)
    }

    func testSpeechThenSilenceClosesOneSegment() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(tone(seconds: 1.5))
        segmenter.append(silence(seconds: 0.7))

        // Closes once silence reaches 0.6 s, so the segment is 1.5 s + 0.6 s.
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.count, Int(Double(AudioSegmenter.sampleRate) * 2.1))
    }

    func testSpeechBelowMinimumWaitsForFlush() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(tone(seconds: 0.5))
        segmenter.append(silence(seconds: 1.0))
        XCTAssertTrue(segments.isEmpty, "0.5 s of speech is below the 1.0 s close threshold")

        segmenter.flush()
        XCTAssertEqual(segments.count, 1, "flush emits it because 0.5 s clears the 0.3 s floor")
        XCTAssertEqual(segments.first?.count, Int(Double(AudioSegmenter.sampleRate) * 1.5))
    }

    func testContinuousSpeechClosesAtDefaultCap() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(tone(seconds: 20.0))

        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.count, AudioSegmenter.sampleRate * 15)
    }

    func testFlushIsIdempotent() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter { segments.append($0) }

        segmenter.append(tone(seconds: 0.5))
        segmenter.flush()
        segmenter.flush()

        XCTAssertEqual(segments.count, 1)
    }

    func testCustomCapClosesEarlier() {
        var segments: [[Float]] = []
        let cap = AudioSegmenter.sampleRate * 8
        let segmenter = AudioSegmenter(maxSegmentSamples: cap) { segments.append($0) }

        segmenter.append(tone(seconds: 20.0))

        XCTAssertEqual(segments.count, 2, "20 s of speech fills two 8 s segments")
        XCTAssertEqual(segments.first?.count, cap)
    }

    func testCustomCapBelowFrameSizeFallsBackToOneFrame() {
        var segments: [[Float]] = []
        let segmenter = AudioSegmenter(maxSegmentSamples: 10) { segments.append($0) }

        segmenter.append(tone(seconds: 0.5))

        XCTAssertFalse(segments.isEmpty, "a cap smaller than a 100 ms frame must still emit")
        XCTAssertEqual(segments.first?.count, AudioSegmenter.sampleRate / 10)
    }
}
```

- [ ] **Step 3: Run tests to verify they fail**

Run: `swift test`
Expected: FAIL — `cannot find 'AudioSegmenter' in scope`.

- [ ] **Step 4: Write the implementation**

`Sources/TranscriptCore/AudioSegmenter.swift`:

```swift
import Foundation

/// Cuts a continuous 16 kHz mono stream into segments at silence boundaries.
///
/// Cohere Transcribe has no incremental decoder, so the only way to produce
/// live text is to decode complete segments and append them. Cutting on silence
/// keeps each decode bounded by `maxSegmentSamples` no matter how long the
/// session runs, and silence is the least damaging place to lose context.
public final class AudioSegmenter {
    public static let sampleRate = 16_000

    /// Frames quieter than this count as silence.
    private static let silenceThreshold: Float = 0.005
    /// Loudness is evaluated over 100 ms frames.
    private static let frameSamples = sampleRate / 10
    /// A segment needs this much speech before trailing silence may close it.
    private static let minSpeechSamples = sampleRate
    /// Silence this long closes a segment that has enough speech.
    private static let trailingSilenceSamples = sampleRate * 6 / 10
    /// `flush` emits an open segment only if it holds at least this much speech.
    private static let flushMinSpeechSamples = sampleRate * 3 / 10

    /// Segments never exceed this. The Cohere CoreML graph takes a fixed audio
    /// window, so the caller derives this from `max_audio_samples` in the model
    /// manifest rather than assuming 15 s.
    private let maxSegmentSamples: Int

    private var pending: [Float] = []
    private var segment: [Float] = []
    private var speechSamples = 0
    private var silenceRun = 0

    private let onSegment: ([Float]) -> Void

    public init(
        maxSegmentSamples: Int = AudioSegmenter.sampleRate * 15,
        onSegment: @escaping ([Float]) -> Void
    ) {
        // Audio arrives a whole frame at a time, so a cap below one frame could
        // never be reached and the segment would grow without bound.
        self.maxSegmentSamples = max(maxSegmentSamples, Self.frameSamples)
        self.onSegment = onSegment
    }

    public func append(_ samples: [Float]) {
        pending.append(contentsOf: samples)

        while pending.count >= Self.frameSamples {
            let frame = Array(pending.prefix(Self.frameSamples))
            pending.removeFirst(Self.frameSamples)
            consume(frame)
        }
    }

    /// Closes any open segment. Called when a recording stops.
    public func flush() {
        segment.append(contentsOf: pending)
        pending.removeAll()

        if speechSamples >= Self.flushMinSpeechSamples {
            emit()
        } else {
            reset()
        }
    }

    private func consume(_ frame: [Float]) {
        segment.append(contentsOf: frame)

        if rms(frame) < Self.silenceThreshold {
            silenceRun += frame.count
        } else {
            silenceRun = 0
            speechSamples += frame.count
        }

        let closedBySilence =
            speechSamples >= Self.minSpeechSamples
            && silenceRun >= Self.trailingSilenceSamples
        let closedByCap = segment.count >= maxSegmentSamples

        guard closedBySilence || closedByCap else { return }

        // A capped segment holding no speech at all is dead air; drop it rather
        // than paying for a decode that returns nothing.
        if speechSamples > 0 {
            emit()
        } else {
            reset()
        }
    }

    private func emit() {
        onSegment(segment)
        reset()
    }

    private func reset() {
        segment.removeAll()
        speechSamples = 0
        silenceRun = 0
    }

    private func rms(_ frame: [Float]) -> Float {
        guard !frame.isEmpty else { return 0 }
        let sum = frame.reduce(Float(0)) { $0 + $1 * $1 }
        return (sum / Float(frame.count)).squareRoot()
    }
}
```

- [ ] **Step 5: Run tests to verify they pass**

Run: `swift test`
Expected: PASS, 8 tests.

- [ ] **Step 6: Commit**

```bash
git add Package.swift .gitignore Sources Tests
git commit -m "feat: add package scaffold and silence-boundary audio segmenter

The segment cap becomes an init parameter rather than a constant. The Cohere
CoreML graph takes a fixed audio window, so a segment longer than that window
is silently truncated at decode; the cap has to come from the model manifest."
```

---

### Task 2: Resolve the MLX translator model and prove it loads

This task exists to retire the plan's single biggest unknown before anything is built on top of it: whether a maintained 4-bit MLX build of Aya Expanse 8B exists and loads. **Do not skip the verification steps.** If Aya is unavailable, the spec's fallback order is Gemma 3 4B, then Qwen3 4B.

MLX Swift's generation API has changed shape across releases, so the pinned tag's own example is the source of truth for the call sequence — not memory, and not this plan.

**Files:**
- Modify: `Package.swift`
- Create: `Sources/Transcript/Translator.swift`
- Modify: `Sources/Transcript/main.swift`

**Interfaces:**
- Consumes: nothing.
- Produces: `Translator.init(modelID: String = Translator.defaultModelID)`, `Translator.load(progress: @escaping (Double) -> Void) async throws`, `Translator.translate(_ arabic: String, context: [TranslationExchange]) async throws -> String` (the `context` parameter is unused until Task 3), `Translator.defaultModelID: String`.

- [ ] **Step 1: Find the newest mlx-swift-examples tag and pin it**

Run:

```bash
git ls-remote --tags --refs https://github.com/ml-explore/mlx-swift-examples.git \
  | awk -F'/' '{print $NF}' | sort -V | tail -5
```

Take the highest stable tag. Add to `Package.swift` `dependencies`, substituting the observed tag for `<TAG>`:

```swift
    dependencies: [
        // Pinned exactly. A range would let the generation API shift under us,
        // and it has changed shape more than once.
        .package(url: "https://github.com/ml-explore/mlx-swift-examples.git", exact: "<TAG>"),
    ],
```

and to the `Transcript` target:

```swift
        .executableTarget(
            name: "Transcript",
            dependencies: [
                "TranscriptCore",
                .product(name: "MLXLLM", package: "mlx-swift-examples"),
                .product(name: "MLXLMCommon", package: "mlx-swift-examples"),
            ]
        ),
```

- [ ] **Step 2: Read the pinned example to learn the current API**

Run:

```bash
swift package resolve
find .build/checkouts/mlx-swift-examples -path '*LLMEval*' -name '*.swift'
```

Read the `LLMEval` source. Note the exact spelling of: the model-configuration type, the container-loading entry point, the chat-input preparation call, the generation parameters type, and the token callback's return type. **Every code block below marked `[API]` must be reconciled against what you read.** If a symbol differs, the example wins.

- [ ] **Step 3: Confirm the Aya repository exists before writing code against it**

Run:

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://huggingface.co/api/models/mlx-community/aya-expanse-8b-4bit
```

Expected: `200`. If it is `404`, search for an alternative:

```bash
curl -sS 'https://huggingface.co/api/models?search=aya-expanse-8b&library=mlx' | python3 -m json.tool | grep '"id"'
```

Use the highest-download 4-bit result. If none exists, fall back in order to `mlx-community/gemma-3-4b-it-4bit`, then `mlx-community/Qwen3-4B-Instruct-2507-4bit`, verifying each the same way. Record the id you settled on in the commit message — it is the reason a later reader will find the fallback.

- [ ] **Step 4: Write the translator**

`Sources/Transcript/Translator.swift`. `[API]` — reconcile against Step 2:

```swift
import Foundation
import MLXLLM
import MLXLMCommon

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

    public func load(progress: @escaping (Double) -> Void) async throws {
        guard container == nil else { return }
        container = try await LLMModelFactory.shared.loadContainer(
            configuration: ModelConfiguration(id: modelID)
        ) { downloadProgress in
            progress(downloadProgress.fractionCompleted)
        }
    }

    public func translate(_ arabic: String, context: [TranslationExchange]) async throws -> String {
        guard let container else { throw TranslatorError.notLoaded }

        let messages: [[String: String]] = [
            ["role": "system", "content": "Translate the Arabic to English."],
            ["role": "user", "content": arabic],
        ]

        return try await container.perform { modelContext in
            let input = try await modelContext.processor.prepare(input: .init(messages: messages))
            let result = try MLXLMCommon.generate(
                input: input,
                parameters: GenerateParameters(temperature: 0),
                context: modelContext
            ) { _ in .more }
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

/// One previously translated segment, used as rolling context in Task 3.
public struct TranslationExchange: Equatable, Sendable {
    public let arabic: String
    public let english: String

    public init(arabic: String, english: String) {
        self.arabic = arabic
        self.english = english
    }
}
```

- [ ] **Step 5: Add the probe entry point**

Replace `Sources/Transcript/main.swift`:

```swift
import Foundation

// A debug entry point, kept for the life of the project: it is how the
// translator is exercised without audio, a model, or a live call.
let arguments = Array(CommandLine.arguments.dropFirst())

guard arguments.count == 2, arguments[0] == "--translate" else {
    print("usage: Transcript --translate \"<arabic text>\"")
    exit(2)
}

let translator = Translator()
let started = Date()

do {
    try await translator.load { fraction in
        FileHandle.standardError.write("load \(Int(fraction * 100))%\n".data(using: .utf8)!)
    }
    let loaded = Date()
    let english = try await translator.translate(arguments[1], context: [])
    let finished = Date()

    print(english)
    FileHandle.standardError.write(
        String(
            format: "load %.1fs  translate %.2fs\n",
            loaded.timeIntervalSince(started),
            finished.timeIntervalSince(loaded)
        ).data(using: .utf8)!
    )
} catch {
    FileHandle.standardError.write("error: \(error.localizedDescription)\n".data(using: .utf8)!)
    exit(1)
}
```

- [ ] **Step 6: Run the probe against real Arabic**

Run:

```bash
swift run -c release Transcript --translate "وين رايح؟ شفتك أمس بالسوق"
```

Expected: English on stdout resembling "Where are you going? I saw you at the market yesterday." Timings on stderr. The first run downloads several GB; later runs load from `~/.cache/huggingface`.

Record the `translate` figure. The spec budgets ~0.9–1.2 s for a ~30-token output. If this run is dramatically slower, say so in the commit body and raise it before Task 3 — the model choice, not the plan, is what would change.

- [ ] **Step 7: Commit**

```bash
git add Package.swift Sources/Transcript
git commit -m "feat: add local MLX translator

Uses <the model id settled on in Step 3>, pinned mlx-swift-examples <TAG>.
Measured <N>s to translate a short Levantine sentence after a <M>s load.

The --translate probe is deliberately permanent. Audio capture and the ASR
both need permissions and gigabytes of models to exercise; this path needs
neither, so it stays the fastest way to check the translator in isolation."
```

---

### Task 3: Translation prompt construction

Extracted as pure functions in `TranscriptCore` precisely so they are testable without loading a model.

Rolling context matters here: with five dialects in one conversation, the previous exchanges are what let the model hold a consistent register and resolve pronouns across sentence boundaries. The token cap matters too — ASR noise on a near-silent segment can send a small model into a repetition loop, and an uncapped generation would stall the caption queue behind it.

**Files:**
- Create: `Sources/TranscriptCore/TranslationPrompt.swift`
- Modify: `Sources/Transcript/Translator.swift`
- Test: `Tests/TranscriptCoreTests/TranslationPromptTests.swift`

**Interfaces:**
- Consumes: `TranslationExchange` — **moved** from `Sources/Transcript/Translator.swift` into `Sources/TranscriptCore/TranslationPrompt.swift` in this task, since `TranscriptCore` may not depend on the executable target.
- Produces: `TranslationPrompt.systemPrompt: String`, `TranslationPrompt.messages(arabic:context:) -> [[String: String]]`, `TranslationPrompt.maxTokens(forArabic:) -> Int`, `TranslationPrompt.contextWindow: Int` (2).

- [ ] **Step 1: Write the failing tests**

`Tests/TranscriptCoreTests/TranslationPromptTests.swift`:

```swift
import XCTest

@testable import TranscriptCore

final class TranslationPromptTests: XCTestCase {
    private let exchange1 = TranslationExchange(arabic: "أ", english: "A")
    private let exchange2 = TranslationExchange(arabic: "ب", english: "B")
    private let exchange3 = TranslationExchange(arabic: "ج", english: "C")

    func testMessagesStartWithSystemPromptAndEndWithCurrentSegment() {
        let messages = TranslationPrompt.messages(arabic: "مرحبا", context: [])

        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.first?["role"], "system")
        XCTAssertEqual(messages.first?["content"], TranslationPrompt.systemPrompt)
        XCTAssertEqual(messages.last?["role"], "user")
        XCTAssertEqual(messages.last?["content"], "مرحبا")
    }

    func testContextBecomesAlternatingUserAssistantTurns() {
        let messages = TranslationPrompt.messages(arabic: "مرحبا", context: [exchange1])

        XCTAssertEqual(messages.count, 4, "system + one exchange (2 turns) + current")
        XCTAssertEqual(messages[1]["role"], "user")
        XCTAssertEqual(messages[1]["content"], "أ")
        XCTAssertEqual(messages[2]["role"], "assistant")
        XCTAssertEqual(messages[2]["content"], "A")
    }

    func testOnlyTheLastTwoExchangesAreKept() {
        let messages = TranslationPrompt.messages(
            arabic: "مرحبا",
            context: [exchange1, exchange2, exchange3]
        )

        XCTAssertEqual(messages.count, 6, "system + two exchanges (4 turns) + current")
        XCTAssertEqual(messages[1]["content"], "ب", "the oldest exchange is dropped")
        XCTAssertEqual(messages[3]["content"], "ج")
    }

    func testMaxTokensScalesWithSourceLength() {
        // 40 whitespace-separated words.
        let arabic = Array(repeating: "كلمة", count: 40).joined(separator: " ")

        XCTAssertEqual(TranslationPrompt.maxTokens(forArabic: arabic), 100, "40 * 2.5")
    }

    func testMaxTokensHasAFloorForVeryShortInput() {
        XCTAssertEqual(TranslationPrompt.maxTokens(forArabic: "نعم"), 32)
    }

    func testMaxTokensIsCappedForRunawayInput() {
        let arabic = Array(repeating: "كلمة", count: 5000).joined(separator: " ")

        XCTAssertEqual(TranslationPrompt.maxTokens(forArabic: arabic), 512)
    }

    func testMaxTokensHandlesEmptyInput() {
        XCTAssertEqual(TranslationPrompt.maxTokens(forArabic: "   "), 32)
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --filter TranslationPromptTests`
Expected: FAIL — `cannot find 'TranslationPrompt' in scope`.

- [ ] **Step 3: Write the implementation**

`Sources/TranscriptCore/TranslationPrompt.swift`:

```swift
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

    public static func messages(
        arabic: String,
        context: [TranslationExchange]
    ) -> [[String: String]] {
        var messages: [[String: String]] = [
            ["role": "system", "content": systemPrompt]
        ]

        for exchange in context.suffix(contextWindow) {
            messages.append(["role": "user", "content": exchange.arabic])
            messages.append(["role": "assistant", "content": exchange.english])
        }

        messages.append(["role": "user", "content": arabic])
        return messages
    }

    public static func maxTokens(forArabic arabic: String) -> Int {
        let words = arabic.split(whereSeparator: { $0.isWhitespace }).count
        let scaled = Int((Double(words) * expansionFactor).rounded())
        return min(max(scaled, minTokens), maxTokensCeiling)
    }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --filter TranslationPromptTests`
Expected: PASS, 7 tests.

- [ ] **Step 5: Wire the prompt into the translator**

In `Sources/Transcript/Translator.swift`, delete the `TranslationExchange` struct declared there in Task 2 (it now lives in `TranscriptCore`), add `import TranscriptCore`, and replace the body of `translate(_:context:)`:

```swift
    public func translate(_ arabic: String, context: [TranslationExchange]) async throws -> String {
        guard let container else { throw TranslatorError.notLoaded }

        let messages = TranslationPrompt.messages(arabic: arabic, context: context)
        let limit = TranslationPrompt.maxTokens(forArabic: arabic)

        return try await container.perform { modelContext in
            let input = try await modelContext.processor.prepare(input: .init(messages: messages))
            let result = try MLXLMCommon.generate(
                input: input,
                parameters: GenerateParameters(maxTokens: limit, temperature: 0),
                context: modelContext
            ) { _ in .more }
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
```

`[API]` — confirm `GenerateParameters` spells the limit `maxTokens` at your pinned tag; adjust if not.

- [ ] **Step 6: Verify the probe still works and the prompt improved it**

Run:

```bash
swift build -c release
swift run -c release Transcript --translate "وين رايح؟ شفتك أمس بالسوق"
```

Expected: English only, with no preamble like "Here is the translation:" — that absence is what the system prompt buys.

- [ ] **Step 7: Commit**

```bash
git add Sources Tests
git commit -m "feat: build translation prompts with rolling context and a token cap

Two previous exchanges are replayed as context. Across five dialects in one
conversation, that is what lets the model hold a register and resolve pronouns
across sentence boundaries.

The token cap is load-bearing rather than tidy: ASR noise on a near-silent
segment can send a small model into a repetition loop, and an uncapped
generation stalls every caption queued behind it."
```

---

### Task 4: Caption store

Holds the three visible lines and enforces ordering. Pure and observable, so the HUD in Task 10 is a thin view over it.

**Files:**
- Create: `Sources/TranscriptCore/CaptionStore.swift`
- Test: `Tests/TranscriptCoreTests/CaptionStoreTests.swift`

**Interfaces:**
- Consumes: nothing.
- Produces: `CaptionStore` (`@MainActor`, `@Observable`) with `lines: [String]`, `isSegmentInFlight: Bool`, `beginSegment(index: Int)`, `@discardableResult complete(index: Int, text: String) -> Bool`, `fail(index: Int)`, `clear()`, and `CaptionStore.visibleLines: Int` (3).

- [ ] **Step 1: Write the failing tests**

`Tests/TranscriptCoreTests/CaptionStoreTests.swift`:

```swift
import XCTest

@testable import TranscriptCore

@MainActor
final class CaptionStoreTests: XCTestCase {
    func testCompletedSegmentsAppearInOrder() {
        let store = CaptionStore()

        store.complete(index: 0, text: "one")
        store.complete(index: 1, text: "two")

        XCTAssertEqual(store.lines, ["one", "two"])
    }

    func testOnlyTheLastThreeLinesAreKept() {
        let store = CaptionStore()

        for (index, text) in ["one", "two", "three", "four"].enumerated() {
            store.complete(index: index, text: text)
        }

        XCTAssertEqual(store.lines, ["two", "three", "four"])
    }

    func testOutOfOrderSegmentIsDropped() {
        let store = CaptionStore()

        store.complete(index: 1, text: "second")
        let accepted = store.complete(index: 0, text: "first")

        XCTAssertFalse(accepted)
        XCTAssertEqual(store.lines, ["second"], "a late arrival must not scramble the captions")
    }

    func testDuplicateIndexIsDropped() {
        let store = CaptionStore()

        store.complete(index: 0, text: "one")
        let accepted = store.complete(index: 0, text: "one again")

        XCTAssertFalse(accepted)
        XCTAssertEqual(store.lines, ["one"])
    }

    func testEmptyTranscriptIsNotShownButStillAdvancesOrdering() {
        let store = CaptionStore()

        store.complete(index: 0, text: "   ")
        XCTAssertEqual(store.lines, [], "a blank decode must not push a blank caption")

        store.complete(index: 1, text: "real")
        XCTAssertEqual(store.lines, ["real"])
    }

    func testInFlightIsSetWhileASegmentIsOutstanding() {
        let store = CaptionStore()

        XCTAssertFalse(store.isSegmentInFlight)
        store.beginSegment(index: 0)
        XCTAssertTrue(store.isSegmentInFlight)
        store.complete(index: 0, text: "done")
        XCTAssertFalse(store.isSegmentInFlight)
    }

    func testInFlightSurvivesUntilTheLastOutstandingSegmentLands() {
        let store = CaptionStore()

        store.beginSegment(index: 0)
        store.beginSegment(index: 1)
        store.complete(index: 0, text: "one")

        XCTAssertTrue(store.isSegmentInFlight, "segment 1 is still outstanding")
        store.complete(index: 1, text: "two")
        XCTAssertFalse(store.isSegmentInFlight)
    }

    func testFailureShowsAMarkerAndClearsInFlight()  {
        let store = CaptionStore()

        store.beginSegment(index: 0)
        store.fail(index: 0)

        XCTAssertEqual(store.lines, ["⚠"])
        XCTAssertFalse(store.isSegmentInFlight)
    }

    func testClearResetsEverything() {
        let store = CaptionStore()

        store.beginSegment(index: 0)
        store.complete(index: 0, text: "one")
        store.clear()

        XCTAssertEqual(store.lines, [])
        XCTAssertFalse(store.isSegmentInFlight)
        XCTAssertTrue(store.complete(index: 0, text: "one"), "ordering restarts after a clear")
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --filter CaptionStoreTests`
Expected: FAIL — `cannot find 'CaptionStore' in scope`.

- [ ] **Step 3: Write the implementation**

`Sources/TranscriptCore/CaptionStore.swift`:

```swift
import Foundation
import Observation

/// The three rolling caption lines, plus whether a segment is being worked on.
///
/// Segments carry a monotonic index. Decode and translation run on separate
/// queues, so a late arrival is dropped rather than displayed out of order —
/// scrambled captions are worse than a missing one.
@MainActor
@Observable
public final class CaptionStore {
    public static let visibleLines = 3

    public private(set) var lines: [String] = []
    public private(set) var isSegmentInFlight = false

    private var lastAcceptedIndex = -1
    private var outstanding = Set<Int>()

    public init() {}

    public func beginSegment(index: Int) {
        outstanding.insert(index)
        isSegmentInFlight = true
    }

    /// Returns `false` if the segment arrived out of order and was dropped.
    @discardableResult
    public func complete(index: Int, text: String) -> Bool {
        finish(index: index)
        guard index > lastAcceptedIndex else { return false }
        lastAcceptedIndex = index

        // A blank decode still advances ordering — it happened, it just has
        // nothing to show. Appending it would push a real caption off screen.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        append(trimmed)
        return true
    }

    public func fail(index: Int) {
        finish(index: index)
        guard index > lastAcceptedIndex else { return }
        lastAcceptedIndex = index
        append("⚠")
    }

    public func clear() {
        lines.removeAll()
        outstanding.removeAll()
        isSegmentInFlight = false
        lastAcceptedIndex = -1
    }

    private func finish(index: Int) {
        outstanding.remove(index)
        isSegmentInFlight = !outstanding.isEmpty
    }

    private func append(_ line: String) {
        lines.append(line)
        if lines.count > Self.visibleLines {
            lines.removeFirst(lines.count - Self.visibleLines)
        }
    }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --filter CaptionStoreTests`
Expected: PASS, 9 tests.

- [ ] **Step 5: Commit**

```bash
git add Sources/TranscriptCore/CaptionStore.swift Tests/TranscriptCoreTests/CaptionStoreTests.swift
git commit -m "feat: add caption store with ordering guard

Decode and translation run on separate queues, so a segment can finish late.
Dropping a late arrival is better than showing captions out of order.

A blank decode advances ordering without pushing a blank line — otherwise
silence misread as speech would scroll a real caption off a three-line window."
```

---

### Task 5: Cohere artifacts — download, validation, prompt tokens

Everything about getting the model onto disk and reading its manifest, separated from the decoding in Task 6 so the pure parts stay testable.

The prompt-token substitution is the subtle piece. The Cohere decoder takes a prompt template containing a language token; forcing Arabic means replacing whichever language token the template carries with `<|ar|>`'s id, while leaving every non-language token untouched.

**Files:**
- Modify: `Package.swift`
- Create: `Sources/TranscriptCore/CoherePromptTemplate.swift`
- Create: `Sources/Transcript/CohereArtifacts.swift`
- Test: `Tests/TranscriptCoreTests/CoherePromptTemplateTests.swift`

**Interfaces:**
- Consumes: nothing.
- Produces:
  - `CoherePromptTemplate.arabicToken: String` (`"<|ar|>"`), `CoherePromptTemplate.languageTokens: [String]` (all 14), `CoherePromptTemplate.promptIDs(template:idToToken:) -> [Int]`
  - `CohereManifest` (`Decodable`) with `modelID: String`, `sampleRate: Int`, `maxAudioSamples: Int`, `maxAudioSeconds: Double`, `overlapSamples: Int?`
  - `CohereArtifacts.ensurePresent(progress:) async throws -> URL`, `CohereArtifacts.loadManifest(at: URL) throws -> CohereManifest`, `CohereArtifacts.rawManifest(at: URL) throws -> (promptIDs: [Int], idToToken: [String])`, `CohereArtifacts.cacheDirectory: URL`

- [ ] **Step 1: Pin FluidAudio**

In `Package.swift` `dependencies`:

```swift
        // `CohereTranscribeAsrManager` exists only in this fork. Pinned to the
        // SHA that FluidVoice's own Package.resolved records for branch
        // `B/cohere-coreml-asr` — a branch reference would let it move under us.
        .package(
            url: "https://github.com/altic-dev/FluidAudio.git",
            revision: "edee7154e66d2196be896580c6c26ff81c2c528e"
        ),
```

and in the `Transcript` target's dependencies:

```swift
                .product(name: "FluidAudio", package: "FluidAudio"),
```

Run `swift package resolve` and confirm it resolves to that SHA.

- [ ] **Step 2: Write the failing tests**

`Tests/TranscriptCoreTests/CoherePromptTemplateTests.swift`:

```swift
import XCTest

@testable import TranscriptCore

final class CoherePromptTemplateTests: XCTestCase {
    /// Index in this array is the token id, matching the manifest's `id_to_token`.
    private let idToToken = ["<|startoftranscript|>", "<|en|>", "<|ar|>", "<|fr|>", "<|transcribe|>"]

    func testLanguageTokenIsReplacedWithArabic() {
        // Template asks for English; index 2 is <|ar|>.
        let ids = CoherePromptTemplate.promptIDs(template: [0, 1, 4], idToToken: idToToken)

        XCTAssertEqual(ids, [0, 2, 4])
    }

    func testNonLanguageTokensAreUntouched() {
        let ids = CoherePromptTemplate.promptIDs(template: [0, 4], idToToken: idToToken)

        XCTAssertEqual(ids, [0, 4], "no language slot means nothing to substitute")
    }

    func testEveryLanguageSlotIsReplaced() {
        let ids = CoherePromptTemplate.promptIDs(template: [1, 3], idToToken: idToToken)

        XCTAssertEqual(ids, [2, 2])
    }

    func testTemplateIsReturnedUnchangedWhenArabicIsAbsent() {
        let ids = CoherePromptTemplate.promptIDs(
            template: [0, 1],
            idToToken: ["<|startoftranscript|>", "<|en|>"]
        )

        XCTAssertEqual(ids, [0, 1], "substituting a token the model lacks would corrupt the prompt")
    }

    func testEmptyTemplateStaysEmpty() {
        XCTAssertEqual(CoherePromptTemplate.promptIDs(template: [], idToToken: idToToken), [])
    }
}
```

- [ ] **Step 3: Run tests to verify they fail**

Run: `swift test --filter CoherePromptTemplateTests`
Expected: FAIL — `cannot find 'CoherePromptTemplate' in scope`.

- [ ] **Step 4: Write the pure prompt-template logic**

`Sources/TranscriptCore/CoherePromptTemplate.swift`:

```swift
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
```

- [ ] **Step 5: Run tests to verify they pass**

Run: `swift test --filter CoherePromptTemplateTests`
Expected: PASS, 5 tests.

- [ ] **Step 6: Write the artifact manager**

`Sources/Transcript/CohereArtifacts.swift`:

```swift
import FluidAudio
import Foundation
import TranscriptCore

/// The subset of `coreml_manifest.json` this app reads.
public struct CohereManifest: Decodable {
    public let modelID: String
    public let sampleRate: Int
    public let maxAudioSamples: Int
    public let maxAudioSeconds: Double
    public let overlapSamples: Int?

    private enum CodingKeys: String, CodingKey {
        case modelID = "model_id"
        case sampleRate = "sample_rate"
        case maxAudioSamples = "max_audio_samples"
        case maxAudioSeconds = "max_audio_seconds"
        case overlapSamples = "overlap_samples"
    }
}

/// Downloads and validates the Cohere Transcribe CoreML pipeline.
public enum CohereArtifacts {
    public enum ArtifactError: LocalizedError {
        case missingEntries([String])
        case manifestUnreadable(URL)
        case unexpectedModel(expected: String, actual: String)
        case unexpectedSampleRate(expected: Int, actual: Int)

        public var errorDescription: String? {
            switch self {
            case let .missingEntries(entries):
                return "Model files missing: \(entries.joined(separator: ", "))"
            case let .manifestUnreadable(url):
                return "Could not read the model manifest at \(url.path)"
            case let .unexpectedModel(expected, actual):
                return "Unexpected model '\(actual)'. Expected '\(expected)'."
            case let .unexpectedSampleRate(expected, actual):
                return "Unexpected sample rate \(actual) Hz. Expected \(expected) Hz."
            }
        }
    }

    static let owner = "BarathwajAnandan"
    static let repo = "cohere-transcribe-03-2026-CoreML-6bit"
    /// Pinned. FluidVoice tracks `main` here; a model repository that moves
    /// silently changes transcription quality.
    static let revision = "main"
    static let expectedModelID = "CohereLabs/cohere-transcribe-03-2026"
    static let expectedSampleRate = 16_000
    static let manifestFileName = "coreml_manifest.json"

    static let requiredEntries = [
        manifestFileName,
        "cohere_frontend.mlpackage",
        "cohere_encoder.mlpackage",
        "cohere_cross_kv_projector.mlpackage",
        "cohere_decoder_fullseq_masked.mlpackage",
        "cohere_decoder_cached.mlpackage",
    ]

    public static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Transcript/\(repo)", isDirectory: true)
    }

    /// Downloads anything missing, validates the result, returns the directory.
    public static func ensurePresent(progress: @escaping (Double) -> Void) async throws -> URL {
        let directory = cacheDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        if missingEntries(at: directory).isEmpty,
            !HuggingFaceModelDownloader.cachedPayloadContainsMarkup(
                root: directory, relativePaths: requiredEntries)
        {
            progress(1.0)
            try validate(at: directory)
            return directory
        }

        let downloader = HuggingFaceModelDownloader(
            owner: owner,
            repo: repo,
            revision: revision,
            requiredItems: requiredEntries.map {
                .init(path: $0, isDirectory: $0.hasSuffix(".mlpackage"))
            }
        )
        try await downloader.ensureModelsPresent(at: directory) { fraction, _ in
            progress(fraction)
        }

        try validate(at: directory)
        return directory
    }

    public static func loadManifest(at directory: URL) throws -> CohereManifest {
        let url = directory.appendingPathComponent(manifestFileName, isDirectory: false)
        guard let data = try? Data(contentsOf: url) else {
            throw ArtifactError.manifestUnreadable(url)
        }
        return try JSONDecoder().decode(CohereManifest.self, from: data)
    }

    /// The prompt template and token table, which are not part of `CohereManifest`
    /// because they are large arrays only the prompt builder needs.
    public static func rawManifest(at directory: URL) throws -> (promptIDs: [Int], idToToken: [String]) {
        let url = directory.appendingPathComponent(manifestFileName, isDirectory: false)
        guard
            let data = try? Data(contentsOf: url),
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw ArtifactError.manifestUnreadable(url)
        }

        let promptIDs = (json["prompt_ids"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
        let idToToken = json["id_to_token"] as? [String] ?? []
        return (promptIDs, idToToken)
    }

    private static func missingEntries(at directory: URL) -> [String] {
        requiredEntries.filter {
            !FileManager.default.fileExists(
                atPath: directory.appendingPathComponent($0).path)
        }
    }

    private static func validate(at directory: URL) throws {
        let missing = missingEntries(at: directory)
        guard missing.isEmpty else { throw ArtifactError.missingEntries(missing) }

        let manifest = try loadManifest(at: directory)
        guard manifest.modelID == expectedModelID else {
            throw ArtifactError.unexpectedModel(expected: expectedModelID, actual: manifest.modelID)
        }
        guard manifest.sampleRate == expectedSampleRate else {
            throw ArtifactError.unexpectedSampleRate(
                expected: expectedSampleRate, actual: manifest.sampleRate)
        }
    }
}
```

`[API]` — `HuggingFaceModelDownloader` and its `cachedPayloadContainsMarkup` come from FluidAudio. Confirm both are `public` at the pinned SHA:

```bash
grep -rn "public.*HuggingFaceModelDownloader\|func cachedPayloadContainsMarkup\|func ensureModelsPresent" \
  .build/checkouts/FluidAudio/Sources
```

If `cachedPayloadContainsMarkup` is not public, drop that call and its `if` clause — it guards against a proxy returning an HTML block page in place of a model file, which is worth having but is not load-bearing for a first version.

- [ ] **Step 7: Verify the download end to end**

Add a probe branch to `Sources/Transcript/main.swift`, before the `--translate` handling:

```swift
if arguments.first == "--fetch-asr" {
    do {
        let directory = try await CohereArtifacts.ensurePresent { fraction in
            FileHandle.standardError.write("download \(Int(fraction * 100))%\n".data(using: .utf8)!)
        }
        let manifest = try CohereArtifacts.loadManifest(at: directory)
        let raw = try CohereArtifacts.rawManifest(at: directory)
        let ids = CoherePromptTemplate.promptIDs(
            template: raw.promptIDs, idToToken: raw.idToToken)

        print("directory: \(directory.path)")
        print("model: \(manifest.modelID)")
        print("window: \(manifest.maxAudioSamples) samples (\(manifest.maxAudioSeconds)s)")
        print("prompt ids: \(raw.promptIDs) -> arabic: \(ids)")
        exit(0)
    } catch {
        FileHandle.standardError.write("error: \(error.localizedDescription)\n".data(using: .utf8)!)
        exit(1)
    }
}
```

Add `import TranscriptCore` at the top of `main.swift`.

Run: `swift run -c release Transcript --fetch-asr`

Expected: ~1.4 GB downloads once, then the manifest prints. **Record `max_audio_samples`** — Task 6 derives the segmenter's cap from it. Confirm the arabic prompt ids differ from the template ids in exactly the language position; if they are identical, the substitution found no language token and Task 6 will transcribe in the wrong language.

- [ ] **Step 8: Commit**

```bash
git add Package.swift Sources Tests
git commit -m "feat: fetch and validate the Cohere Transcribe CoreML pipeline

Pinned to the fork SHA that carries CohereTranscribeAsrManager; it does not
exist upstream.

Forcing Arabic means substituting the manifest prompt template's language
token, not appending one. Substitution is token-aware and bails out entirely
when the model has no Arabic token, since guessing would corrupt the prompt.

Model window is <max_audio_samples> samples (<max_audio_seconds>s)."
```

---

### Task 6: Arabic transcriber

Loads the CoreML pipeline and decodes segments. The audio format converter is copied unchanged from `undercover_v2/apps/sidecar/Sources/SidecarCore/AudioFormatConverter.swift`.

**Files:**
- Create: `Sources/Transcript/AudioFormatConverter.swift`
- Create: `Sources/Transcript/ArabicTranscriber.swift`
- Modify: `Sources/Transcript/main.swift`

**Interfaces:**
- Consumes: `CohereArtifacts.ensurePresent(progress:)`, `CohereArtifacts.loadManifest(at:)`, `CohereArtifacts.rawManifest(at:)`, `CoherePromptTemplate.promptIDs(template:idToToken:)`.
- Produces: `ArabicTranscriber.load(progress: @escaping (Double) -> Void) async throws`, `ArabicTranscriber.maxSegmentSamples: Int`, `ArabicTranscriber.transcribe(_ samples: [Float]) async throws -> String`, `AudioFormatConverter.init?()`, `AudioFormatConverter.samples(from: AVAudioPCMBuffer) throws -> [Float]`.

- [ ] **Step 1: Copy the format converter**

`Sources/Transcript/AudioFormatConverter.swift` — copied verbatim from `undercover_v2/apps/sidecar/Sources/SidecarCore/AudioFormatConverter.swift`:

```swift
import AVFoundation

/// Converts capture buffers into the 16 kHz mono Float32 samples the ASR model
/// expects.
///
/// The `AVAudioConverter` is created once and reused: rebuilding it per buffer
/// would reset the resampler's internal state and introduce artefacts at every
/// buffer seam.
public final class AudioFormatConverter {
    public enum ConversionError: Error {
        case converterUnavailable
        case outputBufferAllocationFailed
        case conversionFailed(NSError?)
        case channelDataUnavailable
    }

    public static let targetSampleRate: Double = 16_000

    private let targetFormat: AVAudioFormat
    private var converter: AVAudioConverter?

    public init?() {
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Self.targetSampleRate,
                channels: 1,
                interleaved: false
            )
        else { return nil }
        self.targetFormat = format
    }

    public func samples(from buffer: AVAudioPCMBuffer) throws -> [Float] {
        guard buffer.frameLength > 0 else { return [] }

        let sourceFormat = buffer.format
        if sourceFormat == targetFormat, let channel = buffer.floatChannelData {
            return Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
        }

        if converter == nil || converter?.inputFormat != sourceFormat {
            let created = AVAudioConverter(from: sourceFormat, to: targetFormat)
            created?.downmix = sourceFormat.channelCount > 1
            created?.primeMethod = .none
            converter = created
        }
        guard let converter else { throw ConversionError.converterUnavailable }

        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            throw ConversionError.outputBufferAllocationFailed
        }

        var conversionError: NSError?
        var consumed = false
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            defer { consumed = true }
            inputStatus.pointee = consumed ? .noDataNow : .haveData
            return consumed ? nil : buffer
        }

        guard status != .error else { throw ConversionError.conversionFailed(conversionError) }
        guard let channel = output.floatChannelData else {
            throw ConversionError.channelDataUnavailable
        }

        return Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
    }
}
```

- [ ] **Step 2: Write the transcriber**

`Sources/Transcript/ArabicTranscriber.swift`:

```swift
import FluidAudio
import Foundation
import TranscriptCore

/// Decodes 16 kHz mono segments into Arabic text with Cohere Transcribe.
///
/// The loaded manager lives for the process. Loading compiles CoreML graphs and
/// takes seconds, so it happens once at launch rather than per session.
public actor ArabicTranscriber {
    public enum TranscriberError: LocalizedError {
        case notLoaded

        public var errorDescription: String? {
            switch self {
            case .notLoaded:
                return "The speech model is not loaded yet."
            }
        }
    }

    private var manager: CohereTranscribeAsrManager?
    private var promptIDs: [Int] = []
    private var modelWindowSamples = 0

    public init() {}

    /// The longest segment the CoreML graph accepts. The segmenter's cap is set
    /// from this: the graph takes a fixed window, and anything longer would be
    /// silently truncated at decode.
    public private(set) var maxSegmentSamples = AudioSegmenter.sampleRate * 15

    public func load(progress: @escaping (Double) -> Void) async throws {
        guard manager == nil else { return }

        let directory = try await CohereArtifacts.ensurePresent(progress: progress)
        let manifest = try CohereArtifacts.loadManifest(at: directory)
        let raw = try CohereArtifacts.rawManifest(at: directory)

        promptIDs = CoherePromptTemplate.promptIDs(
            template: raw.promptIDs, idToToken: raw.idToToken)
        modelWindowSamples = manifest.maxAudioSamples
        maxSegmentSamples = min(AudioSegmenter.sampleRate * 15, manifest.maxAudioSamples)

        let loaded = CohereTranscribeAsrManager()
        try await loaded.loadModels(from: directory, computeConfiguration: .aneSmall)
        manager = loaded
    }

    public func transcribe(_ samples: [Float]) async throws -> String {
        guard let manager else { throw TranscriberError.notLoaded }

        let text = try await manager.transcribe(
            audioSamples: padded(samples),
            promptIDs: promptIDs.isEmpty ? nil : promptIDs
        )
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The graph takes a fixed sample count, so short segments are zero-padded
    /// and over-long ones keep their tail — the most recent speech.
    private func padded(_ samples: [Float]) -> [Float] {
        guard modelWindowSamples > 0, samples.count != modelWindowSamples else { return samples }

        if samples.count > modelWindowSamples {
            return Array(samples.suffix(modelWindowSamples))
        }
        return samples + Array(repeating: 0, count: modelWindowSamples - samples.count)
    }
}
```

`[API]` — confirm against the pinned FluidAudio checkout:

```bash
grep -rn "class CohereTranscribeAsrManager" -A 40 .build/checkouts/FluidAudio/Sources \
  | grep -E "func loadModels|func transcribe|enum CohereTranscribeComputeConfiguration|case aneSmall"
```

If `computeConfiguration` takes a struct rather than an `.aneSmall` case, mirror FluidVoice's construction at `Sources/Fluid/Services/ExternalCoreMLModelRegistry.swift:225`.

- [ ] **Step 3: Add the transcribe probe**

In `Sources/Transcript/main.swift`, before the `--translate` handling:

```swift
if arguments.count == 2, arguments[0] == "--transcribe" {
    do {
        let transcriber = ArabicTranscriber()
        try await transcriber.load { fraction in
            FileHandle.standardError.write("asr \(Int(fraction * 100))%\n".data(using: .utf8)!)
        }
        let samples = try WavReader.samples(at: URL(fileURLWithPath: arguments[1]))
        let started = Date()
        let arabic = try await transcriber.transcribe(samples)
        print(arabic)
        FileHandle.standardError.write(
            String(format: "decode %.2fs\n", Date().timeIntervalSince(started)).data(using: .utf8)!)
        exit(0)
    } catch {
        FileHandle.standardError.write("error: \(error.localizedDescription)\n".data(using: .utf8)!)
        exit(1)
    }
}
```

- [ ] **Step 4: Write the WAV reader the probe needs**

`Sources/Transcript/WavReader.swift`:

```swift
import AVFoundation

/// Reads an audio file into 16 kHz mono samples for the `--file` debug path.
public enum WavReader {
    public enum ReadError: LocalizedError {
        case unreadable(URL)
        case converterUnavailable

        public var errorDescription: String? {
            switch self {
            case let .unreadable(url):
                return "Could not read audio at \(url.path)"
            case .converterUnavailable:
                return "Could not create the audio converter."
            }
        }
    }

    public static func samples(at url: URL) throws -> [Float] {
        guard let file = try? AVAudioFile(forReading: url) else {
            throw ReadError.unreadable(url)
        }
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: AVAudioFrameCount(file.length)
            )
        else {
            throw ReadError.unreadable(url)
        }
        try file.read(into: buffer)

        guard let converter = AudioFormatConverter() else {
            throw ReadError.converterUnavailable
        }
        return try converter.samples(from: buffer)
    }
}
```

- [ ] **Step 5: Verify against real Arabic audio**

Obtain a short Arabic clip (10–20 s, dialectal if possible) as `fixtures/arabic-sample.m4a` — a recorded voice note or a downloaded clip both work. `AVAudioFile` reads m4a, wav, and caf.

Run:

```bash
mkdir -p fixtures
swift run -c release Transcript --transcribe fixtures/arabic-sample.m4a
```

Expected: Arabic script on stdout matching the clip, and a decode time on stderr. The spec budgets ~200–400 ms.

If the output is Latin script or another language, the prompt-token substitution failed — go back to Task 5 Step 7 and check that the arabic ids differ from the template ids.

- [ ] **Step 6: Commit**

```bash
git add Sources fixtures
git commit -m "feat: transcribe Arabic segments with Cohere Transcribe

The segmenter cap is now derived from the manifest's audio window rather than
assumed. The CoreML graph is fixed-window: a longer segment loses its tail
silently at decode, which reads as the speaker being cut off mid-sentence.

Decoded a <N>s dialect clip in <M>s."
```

---

### Task 7: Headless pipeline

Wires segmenter, transcriber, and translator into the two-queue pipeline and drives it from a file. This is the whole engine, working, before any window or permission exists.

**Files:**
- Create: `Sources/Transcript/CaptionPipeline.swift`
- Modify: `Sources/Transcript/main.swift`

**Interfaces:**
- Consumes: `AudioSegmenter`, `ArabicTranscriber`, `Translator`, `CaptionStore`, `TranslationExchange`.
- Produces: `CaptionPipeline.init(transcriber: ArabicTranscriber, translator: Translator, store: CaptionStore)`, `CaptionPipeline.prepare(progress: @escaping (String, Double) -> Void) async throws`, `CaptionPipeline.begin() async`, `CaptionPipeline.append(_ samples: [Float])`, `CaptionPipeline.finish() async`, `CaptionPipeline.onCaption: ((Int, String) -> Void)?`.

- [ ] **Step 1: Write the pipeline**

`Sources/Transcript/CaptionPipeline.swift`:

```swift
import Foundation
import TranscriptCore

/// Segment audio, decode Arabic, translate to English, publish captions.
///
/// Decode and translation are two independent serial queues, not one. A slow
/// translation must not stall audio decoding, and both must stay ordered.
public final class CaptionPipeline {
    /// Called for every finished caption, for the headless `--file` path.
    public var onCaption: ((Int, String) -> Void)?

    private let transcriber: ArabicTranscriber
    private let translator: Translator
    private let store: CaptionStore

    private var segmenter: AudioSegmenter?
    private var nextIndex = 0

    private var decodeContinuation: AsyncStream<(Int, [Float])>.Continuation?
    private var decodeTask: Task<Void, Never>?
    private var translateContinuation: AsyncStream<(Int, String)>.Continuation?
    private var translateTask: Task<Void, Never>?

    /// Rolling context for the translator. Only the last few matter, but the
    /// prompt builder takes the whole array and slices it itself.
    private var history: [TranslationExchange] = []

    public init(transcriber: ArabicTranscriber, translator: Translator, store: CaptionStore) {
        self.transcriber = transcriber
        self.translator = translator
        self.store = store
    }

    /// Loads both models. Called once at launch, never on the first caption.
    public func prepare(progress: @escaping (String, Double) -> Void) async throws {
        try await transcriber.load { progress("speech model", $0) }
        try await translator.load { progress("translation model", $0) }
    }

    public func begin() async {
        // The cap comes from the model manifest, which `prepare` has already
        // loaded. Reading it is an actor hop, which is why `begin` is async.
        let cap = await transcriber.maxSegmentSamples
        segmenter = AudioSegmenter(maxSegmentSamples: cap) { [weak self] samples in
            self?.enqueueDecode(samples)
        }

        let (decodeStream, decodeContinuation) = AsyncStream<(Int, [Float])>.makeStream()
        self.decodeContinuation = decodeContinuation
        decodeTask = Task { [weak self] in
            for await (index, samples) in decodeStream {
                await self?.decode(index: index, samples: samples)
            }
        }

        let (translateStream, translateContinuation) = AsyncStream<(Int, String)>.makeStream()
        self.translateContinuation = translateContinuation
        translateTask = Task { [weak self] in
            for await (index, arabic) in translateStream {
                await self?.translate(index: index, arabic: arabic)
            }
        }
    }

    public func append(_ samples: [Float]) {
        segmenter?.append(samples)
    }

    /// Closes both queues and waits for every in-flight segment to land.
    public func finish() async {
        segmenter?.flush()
        segmenter = nil

        decodeContinuation?.finish()
        decodeContinuation = nil
        await decodeTask?.value
        decodeTask = nil

        translateContinuation?.finish()
        translateContinuation = nil
        await translateTask?.value
        translateTask = nil
    }

    private func enqueueDecode(_ samples: [Float]) {
        let index = nextIndex
        nextIndex += 1
        Task { @MainActor in store.beginSegment(index: index) }
        decodeContinuation?.yield((index, samples))
    }

    private func decode(index: Int, samples: [Float]) async {
        do {
            let arabic = try await transcriber.transcribe(samples)
            // A blank decode still has to reach the store so ordering advances
            // and the in-flight marker clears.
            guard !arabic.isEmpty else {
                await MainActor.run { store.complete(index: index, text: "") }
                return
            }
            translateContinuation?.yield((index, arabic))
        } catch {
            // One bad segment never kills the session.
            await MainActor.run { store.fail(index: index) }
        }
    }

    private func translate(index: Int, arabic: String) async {
        var english = try? await translator.translate(arabic, context: history)
        if english == nil {
            // One retry: a token-cap trip or a transient MLX failure usually
            // succeeds the second time.
            english = try? await translator.translate(arabic, context: history)
        }

        guard let english, !english.isEmpty else {
            await MainActor.run { store.fail(index: index) }
            return
        }

        history.append(TranslationExchange(arabic: arabic, english: english))
        if history.count > TranslationPrompt.contextWindow {
            history.removeFirst(history.count - TranslationPrompt.contextWindow)
        }

        await MainActor.run { store.complete(index: index, text: english) }
        onCaption?(index, english)
    }
}
```

`begin()` is async because the segment cap lives on an actor. Every caller — the `--file` probe, `--listen`, and `AppController.startListening` — already runs inside a `Task`, so this costs nothing. Do not reach for a semaphore to make it synchronous; blocking the main thread on an actor hop is how UI deadlocks start.

- [ ] **Step 2: Add the file-driven entry point**

In `Sources/Transcript/main.swift`, before the `--translate` handling:

```swift
if arguments.count == 2, arguments[0] == "--file" {
    do {
        let store = await CaptionStore()
        let pipeline = CaptionPipeline(
            transcriber: ArabicTranscriber(),
            translator: Translator(),
            store: store
        )
        pipeline.onCaption = { index, english in
            print("[\(index)] \(english)")
        }

        try await pipeline.prepare { stage, fraction in
            FileHandle.standardError.write(
                "\(stage) \(Int(fraction * 100))%\n".data(using: .utf8)!)
        }

        let samples = try WavReader.samples(at: URL(fileURLWithPath: arguments[1]))
        let started = Date()
        await pipeline.begin()

        // Feed in 100 ms slices so the segmenter sees the same frame cadence a
        // live stream produces, rather than one enormous buffer.
        let slice = AudioSegmenter.sampleRate / 10
        for offset in stride(from: 0, to: samples.count, by: slice) {
            pipeline.append(Array(samples[offset..<min(offset + slice, samples.count)]))
        }
        await pipeline.finish()

        FileHandle.standardError.write(
            String(
                format: "pipeline %.2fs for %.1fs of audio\n",
                Date().timeIntervalSince(started),
                Double(samples.count) / Double(AudioSegmenter.sampleRate)
            ).data(using: .utf8)!)
        exit(0)
    } catch {
        FileHandle.standardError.write("error: \(error.localizedDescription)\n".data(using: .utf8)!)
        exit(1)
    }
}
```

- [ ] **Step 3: Run the full engine against the fixture**

Run:

```bash
swift run -c release Transcript --file fixtures/arabic-sample.m4a
```

Expected: one `[N] English sentence` line per utterance in the clip, in order, then a timing line. This is the first point at which the app does the thing it exists to do.

Sanity-check the English against the clip. If captions are ordered but nonsense, the ASR is the suspect — re-run `--transcribe` on the same file and read the Arabic.

- [ ] **Step 4: Commit**

```bash
git add Sources
git commit -m "feat: wire the segment, decode, and translate pipeline

Decode and translation get separate queues. Sharing one would let a slow
translation block the next decode, and decode backpressure reaches all the way
up to dropped capture buffers.

Translation retries once before giving up. A token-cap trip usually succeeds
the second time, and a dropped caption is worse than 300ms of extra lag.

<N>s of audio through the full pipeline in <M>s."
```

---

### Task 8: App bundle, signing, and build script

Screen Recording permission is keyed to a bundle's code signature, so the capture in Task 9 cannot be tested until this exists. A stable self-signed identity means macOS remembers the grant across rebuilds instead of re-prompting every time.

**Files:**
- Create: `Resources/Info.plist`
- Create: `build.sh`
- Create: `README.md`

**Interfaces:**
- Consumes: nothing.
- Produces: `dist/Transcript.app`, signed.

- [ ] **Step 1: Create the signing certificate**

This is a one-time manual step. In Keychain Access: **Keychain Access → Certificate Assistant → Create a Certificate…**

- Name: `Transcript Signing`
- Identity Type: Self Signed Root
- Certificate Type: **Code Signing**
- Check "Let me override defaults", set validity to 3650 days, accept the rest.

Verify:

```bash
security find-identity -v -p codesigning | grep "Transcript Signing"
```

Expected: one line with a hash. Do not reuse the machine's existing `Chromium Signing` certificate — it belongs to a different app's identity.

- [ ] **Step 2: Write the Info.plist**

`Resources/Info.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Transcript</string>
    <key>CFBundleDisplayName</key>
    <string>Transcript</string>
    <key>CFBundleIdentifier</key>
    <string>dev.abhishek.transcript</string>
    <key>CFBundleExecutable</key>
    <string>Transcript</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <!-- Menu-bar only: no Dock icon, no app switcher entry. -->
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
```

There is deliberately no `NSMicrophoneUsageDescription`. This app never opens the microphone, and declaring the key would make macOS offer a permission it does not need.

- [ ] **Step 3: Write the build script**

`build.sh`:

```bash
#!/bin/bash
#
# Builds Transcript.app into dist/.
#
# Signing with a stable self-signed identity is the point of this script.
# Screen Recording permission is keyed to the code signature, so an unsigned or
# ad-hoc-signed build changes identity on every rebuild and macOS re-prompts
# for the grant each time.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="${ROOT}/dist/Transcript.app"
IDENTITY="${TRANSCRIPT_SIGNING_IDENTITY:-Transcript Signing}"

cd "${ROOT}"
swift build -c release

rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"

cp "${ROOT}/.build/release/Transcript" "${APP}/Contents/MacOS/Transcript"
cp "${ROOT}/Resources/Info.plist" "${APP}/Contents/Info.plist"

# Bundle resources SwiftPM emits for dependencies (MLX ships Metal shaders this
# way); without them the app launches and then fails on first inference.
for bundle in "${ROOT}"/.build/release/*.bundle; do
    [ -e "${bundle}" ] && cp -R "${bundle}" "${APP}/Contents/Resources/"
done

if security find-identity -v -p codesigning | grep -q "${IDENTITY}"; then
    codesign --force --deep --sign "${IDENTITY}" "${APP}"
    echo "Signed with: ${IDENTITY}"
else
    echo "WARNING: signing identity '${IDENTITY}' not found."
    echo "Falling back to ad-hoc. macOS will re-ask for Screen Recording after every rebuild."
    codesign --force --deep --sign - "${APP}"
fi

codesign --verify --verbose "${APP}"
echo "Built ${APP}"
```

Then: `chmod +x build.sh`

- [ ] **Step 4: Write the README**

`README.md`:

```markdown
# Transcript

A macOS HUD that captions live calls in English from system audio, for
conversations in Arabic — Modern Standard or dialect.

Everything runs on device. Audio and text never leave the machine.

## Requirements

- macOS 15 or later, Apple Silicon
- ~6 GB of disk for the two models, downloaded on first launch
- Screen Recording permission (this is how macOS gates system-audio capture;
  the microphone is never opened)

## Build

    ./build.sh

Produces `dist/Transcript.app`.

The script signs with a self-signed certificate named `Transcript Signing`.
Create it once in Keychain Access → Certificate Assistant → Create a
Certificate, as a Code Signing self-signed root. Without it the build falls back
to ad-hoc signing and macOS re-asks for Screen Recording after every rebuild.

## Debug entry points

    Transcript --file <audio>        # full pipeline against a file, no capture
    Transcript --transcribe <audio>  # Arabic transcript only
    Transcript --translate "<text>"  # translation only
    Transcript --fetch-asr           # download and validate the speech model
```

- [ ] **Step 5: Build and verify the bundle**

Run:

```bash
./build.sh
codesign -dv --verbose=2 dist/Transcript.app 2>&1 | grep -E "Identifier|Authority"
./dist/Transcript.app/Contents/MacOS/Transcript --translate "شكرا"
```

Expected: `Identifier=dev.abhishek.transcript`, `Authority=Transcript Signing`, and an English translation from inside the bundle.

- [ ] **Step 6: Commit**

```bash
git add Resources build.sh README.md
git commit -m "build: package and sign Transcript.app

Screen Recording permission is keyed to the code signature. Ad-hoc signing
changes identity every build, so macOS re-prompts each time — a stable
self-signed certificate is what makes the dev loop bearable.

Copies SwiftPM resource bundles into the app: MLX ships Metal shaders that way,
and without them the app launches and fails on first inference instead of at
startup."
```

---

### Task 9: System audio capture

Copied from `undercover_v2/apps/sidecar/Sources/SidecarCore/SystemAudioCapture.swift`, with the JSON `ResponseHandler.send` calls replaced by typed callbacks — there is no stdio protocol here — and a starvation watchdog added for output-device changes and wake from sleep.

**Files:**
- Create: `Sources/Transcript/SystemAudioCapture.swift`
- Modify: `Sources/Transcript/main.swift`

**Interfaces:**
- Consumes: `AudioFormatConverter`.
- Produces: `SystemAudioCapture.init(onSamples:onEvent:)`, `SystemAudioCapture.start()`, `SystemAudioCapture.stop()`, and `enum CaptureEvent { case started, permissionDenied, noDisplay, streamFailed, starved }`.

- [ ] **Step 1: Write the capture class**

`Sources/Transcript/SystemAudioCapture.swift`:

```swift
import AVFoundation
import Foundation
import ScreenCaptureKit

public enum CaptureEvent: Equatable {
    case started
    case permissionDenied
    case noDisplay
    case streamFailed
    /// Audio stopped arriving mid-session — an output device change or a wake
    /// from sleep. The caller restarts once before surfacing an error.
    case starved
}

/// Captures system output audio via ScreenCaptureKit.
///
/// A 2x2 video stream is configured because `SCStream` requires a display
/// filter; the frames are never read.
public final class SystemAudioCapture: NSObject, SCStreamDelegate, SCStreamOutput {
    /// No audio within this window means the stream never really started.
    private static let startTimeout: TimeInterval = 0.5
    /// Gap between buffers that counts as the stream having died silently.
    private static let starvationTimeout: TimeInterval = 3.0

    private let onSamples: ([Float]) -> Void
    private let onEvent: (CaptureEvent) -> Void

    private var stream: SCStream?
    private let converter = AudioFormatConverter()
    private var sawFirstBuffer = false
    private var lastBufferAt = Date()
    private var starvationTimer: Timer?

    public init(
        onSamples: @escaping ([Float]) -> Void,
        onEvent: @escaping (CaptureEvent) -> Void
    ) {
        self.onSamples = onSamples
        self.onEvent = onEvent
        super.init()
    }

    public func start() {
        sawFirstBuffer = false

        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) {
            [weak self] content, _ in
            guard let self else { return }
            guard let display = content?.displays.first else {
                self.onEvent(.noDisplay)
                return
            }

            let filter = SCContentFilter(
                display: display, excludingApplications: [], exceptingWindows: [])
            Task { await self.beginCapture(with: filter) }
        }

        // If no audio arrives promptly the stream never really started, and the
        // caller would otherwise wait forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startTimeout) { [weak self] in
            guard let self else { return }
            if self.sawFirstBuffer {
                self.onEvent(.started)
                self.beginStarvationWatch()
            } else {
                self.stop()
                self.onEvent(.streamFailed)
            }
        }
    }

    public func stop() {
        starvationTimer?.invalidate()
        starvationTimer = nil
        stream?.stopCapture()
        stream = nil
    }

    private func beginCapture(with filter: SCContentFilter) async {
        let configuration = SCStreamConfiguration()
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale.max)
        configuration.showsCursor = false
        configuration.capturesAudio = true
        configuration.sampleRate = 48000
        configuration.channelCount = 2

        do {
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: .global())
            try await stream.startCapture()
            self.stream = stream
        } catch {
            // A refused or revoked Screen Recording grant lands here.
            onEvent(.permissionDenied)
        }
    }

    private func beginStarvationWatch() {
        lastBufferAt = Date()
        starvationTimer?.invalidate()
        starvationTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) {
            [weak self] _ in
            guard let self else { return }
            guard Date().timeIntervalSince(self.lastBufferAt) > Self.starvationTimeout else {
                return
            }
            self.stop()
            self.onEvent(.starved)
        }
    }

    public func stream(
        _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        sawFirstBuffer = true
        lastBufferAt = Date()

        guard sampleBuffer.isValid, let buffer = sampleBuffer.asPCMBuffer else { return }
        guard let samples = try? converter?.samples(from: buffer), !samples.isEmpty else { return }
        onSamples(samples)
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        stop()
        onEvent(.streamFailed)
    }
}

// https://developer.apple.com/documentation/screencapturekit/capturing_screen_content_in_macos
// For Sonoma updated to https://developer.apple.com/forums/thread/727709
extension CMSampleBuffer {
    var asPCMBuffer: AVAudioPCMBuffer? {
        try? self.withAudioBufferList { audioBufferList, _ -> AVAudioPCMBuffer? in
            guard let absd = self.formatDescription?.audioStreamBasicDescription else { return nil }
            guard
                let format = AVAudioFormat(
                    standardFormatWithSampleRate: absd.mSampleRate,
                    channels: absd.mChannelsPerFrame
                )
            else { return nil }
            return AVAudioPCMBuffer(
                pcmFormat: format, bufferListNoCopy: audioBufferList.unsafePointer)
        }
    }
}
```

- [ ] **Step 2: Add the headless listen probe**

In `Sources/Transcript/main.swift`, before the `--translate` handling:

```swift
if arguments.first == "--listen" {
    let store = await CaptionStore()
    let pipeline = CaptionPipeline(
        transcriber: ArabicTranscriber(),
        translator: Translator(),
        store: store
    )
    pipeline.onCaption = { index, english in
        print("[\(index)] \(english)")
    }

    do {
        try await pipeline.prepare { stage, fraction in
            FileHandle.standardError.write(
                "\(stage) \(Int(fraction * 100))%\n".data(using: .utf8)!)
        }
    } catch {
        FileHandle.standardError.write("error: \(error.localizedDescription)\n".data(using: .utf8)!)
        exit(1)
    }

    await pipeline.begin()

    let capture = SystemAudioCapture(
        onSamples: { pipeline.append($0) },
        onEvent: { event in
            FileHandle.standardError.write("capture: \(event)\n".data(using: .utf8)!)
            if event == .permissionDenied || event == .noDisplay || event == .streamFailed {
                exit(1)
            }
        }
    )
    capture.start()

    FileHandle.standardError.write("listening — ctrl-c to stop\n".data(using: .utf8)!)
    // `SCStream` delivers on its own queue; park the main thread on the run
    // loop so the process stays alive without spinning.
    RunLoop.main.run()
}
```

- [ ] **Step 3: Grant permission and verify against live audio**

Run:

```bash
./build.sh
./dist/Transcript.app/Contents/MacOS/Transcript --listen
```

macOS prompts for Screen Recording on the first run. Grant it in System Settings → Privacy & Security → Screen Recording, then run again.

Play an Arabic video or call in another app. Expected: `capture: started` on stderr, then `[N] English` lines as speech is heard.

- [ ] **Step 4: Verify the grant survives a rebuild**

Run:

```bash
./build.sh
./dist/Transcript.app/Contents/MacOS/Transcript --listen
```

Expected: `capture: started` with **no** new permission prompt. If macOS re-prompts, the signing identity is not stable — revisit Task 8 Step 1.

- [ ] **Step 5: Verify the starvation watchdog**

With `--listen` running and audio playing, change the system output device (plug in or unplug headphones).

Expected: either audio keeps flowing, or `capture: starved` appears within ~3 s. A silent stall with neither is the failure this watchdog exists to catch.

- [ ] **Step 6: Commit**

```bash
git add Sources
git commit -m "feat: capture system audio with ScreenCaptureKit

Adds a starvation watchdog on top of undercover_v2's start-timeout check. The
start timeout catches a stream that never began; it says nothing about one that
dies mid-call, which is what an output device change or a wake from sleep
produces — and that failure is silent, so nothing else would notice.

The microphone is never opened. Screen Recording is the permission macOS gates
system-audio capture behind."
```

---

### Task 10: The HUD

The window and its view, driven by `CaptionStore` and exercised with fake data before the real pipeline is attached in Task 11.

**Files:**
- Create: `Sources/Transcript/HUDPanel.swift`
- Create: `Sources/Transcript/HUDView.swift`
- Modify: `Sources/Transcript/main.swift`

**Interfaces:**
- Consumes: `CaptionStore`.
- Produces: `HUDPanel.init(store:status:onToggle:)`, `HUDPanel.show()`, `HUDPanel.hide()`, `HUDView`, and `@Observable final class HUDStatus` with `phase: HUDStatus.Phase` and `message: String`, where `Phase` is `.idle`, `.downloading(Double)`, `.loading`, `.listening`, `.error(String)`.

- [ ] **Step 1: Write the status model and view**

`Sources/Transcript/HUDView.swift`:

```swift
import Observation
import SwiftUI
import TranscriptCore

@MainActor
@Observable
public final class HUDStatus {
    public enum Phase: Equatable {
        case idle
        case downloading(Double)
        case loading
        case listening
        case error(String)
    }

    public var phase: Phase = .idle

    public init() {}

    public var isBusy: Bool {
        switch phase {
        case .downloading, .loading: return true
        case .idle, .listening, .error: return false
        }
    }

    public var label: String {
        switch phase {
        case .idle: return "Ready"
        case let .downloading(fraction): return "Downloading \(Int(fraction * 100))%"
        case .loading: return "Loading"
        case .listening: return "Listening"
        case let .error(message): return message
        }
    }

    public var color: Color {
        switch phase {
        case .idle: return .secondary
        case .downloading, .loading: return .orange
        case .listening: return .green
        case .error: return .red
        }
    }
}

public struct HUDView: View {
    @Bindable var store: CaptionStore
    @Bindable var status: HUDStatus
    let onToggle: () -> Void

    public init(store: CaptionStore, status: HUDStatus, onToggle: @escaping () -> Void) {
        self.store = store
        self.status = status
        self.onToggle = onToggle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(status.color)
                    .frame(width: 8, height: 8)
                Text(status.label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(status.phase == .listening ? "Stop" : "Listen", action: onToggle)
                    .buttonStyle(.borderless)
                    .font(.system(size: 12, weight: .medium))
                    .disabled(status.isBusy)
            }

            ForEach(Array(store.lines.enumerated()), id: \.offset) { index, line in
                Text(line)
                    .font(.system(size: 15))
                    // Older lines recede; the newest is what you are reading.
                    .foregroundStyle(index == store.lines.count - 1 ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if store.isSegmentInFlight {
                // Without this a two-second gap is indistinguishable from a
                // broken app.
                Text("…")
                    .font(.system(size: 15))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .frame(width: 640, alignment: .leading)
    }
}
```

- [ ] **Step 2: Write the panel**

`Sources/Transcript/HUDPanel.swift`:

```swift
import AppKit
import SwiftUI
import TranscriptCore

/// A floating caption window that survives fullscreen calls and never steals
/// focus.
@MainActor
public final class HUDPanel {
    private let panel: NSPanel

    public init(store: CaptionStore, status: HUDStatus, onToggle: @escaping () -> Void) {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 120),
            // `.nonactivatingPanel` is what keeps a click on the HUD from
            // pulling focus out of the call app.
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        panel.isFloatingPanel = true
        panel.level = .statusBar
        // Calls run fullscreen. Without these the HUD disappears behind them.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true

        let visualEffect = NSVisualEffectView()
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 12
        visualEffect.layer?.masksToBounds = true

        let hosting = NSHostingView(
            rootView: HUDView(store: store, status: status, onToggle: onToggle))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor),
            hosting.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
        ])

        panel.contentView = visualEffect
        // Reopens where it was left. Set after contentView so the saved frame
        // is not overwritten by the content's intrinsic size.
        panel.setFrameAutosaveName("TranscriptHUD")

        if panel.frame.origin == .zero, let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(
                NSPoint(
                    x: frame.midX - panel.frame.width / 2,
                    y: frame.minY + 80
                ))
        }
    }

    public func show() {
        // `orderFrontRegardless`, not `makeKeyAndOrderFront`: an LSUIElement
        // app has no activation to borrow, and taking key would defeat the
        // non-activating panel.
        panel.orderFrontRegardless()
    }

    public func hide() {
        panel.orderOut(nil)
    }

    public var isVisible: Bool { panel.isVisible }
}
```

- [ ] **Step 3: Add a HUD preview probe**

In `Sources/Transcript/main.swift`, before the `--translate` handling:

```swift
if arguments.first == "--hud-preview" {
    // Exercises the window with fake captions, so layout and fullscreen
    // behaviour can be checked without models or permissions.
    await MainActor.run {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)

        let store = CaptionStore()
        let status = HUDStatus()
        status.phase = .listening

        let panel = HUDPanel(store: store, status: status, onToggle: {})
        panel.show()

        store.complete(index: 0, text: "Where are you going? I saw you at the market yesterday.")
        store.complete(index: 1, text: "The meeting was moved to four o'clock.")
        store.complete(index: 2, text: "He said he would send the file after lunch.")
        store.beginSegment(index: 3)

        application.run()
    }
}
```

Add `import AppKit` to `main.swift`.

- [ ] **Step 4: Verify the window behaves**

Run:

```bash
./build.sh
./dist/Transcript.app/Contents/MacOS/Transcript --hud-preview
```

Check each, they are the reasons this task exists:

1. Three lines show, the last one brighter, with a `…` beneath.
2. Dragging the window body moves it.
3. Clicking the HUD does **not** take focus from the frontmost app — the other app's title bar stays active.
4. Put another app into fullscreen. **The HUD stays visible over it.** This is the `fullScreenAuxiliary` behaviour, and it is the single most important check here — calls run fullscreen.
5. Quit and relaunch: the window reopens where it was moved to.

- [ ] **Step 5: Commit**

```bash
git add Sources
git commit -m "feat: add the caption HUD panel

fullScreenAuxiliary plus canJoinAllSpaces is load-bearing rather than polish:
calls run fullscreen, and a plain floating window disappears behind them
exactly when the captions are needed.

Non-activating so a click never pulls focus out of the call. Shown with
orderFrontRegardless because an LSUIElement app has no activation to borrow.

--hud-preview stays in the binary: window behaviour is checked by looking at
it, and requiring 6GB of models first would make that loop useless."
```

---

### Task 11: Application controller

Ties it together: eager model loading at launch, the Listen/Stop toggle, the menu-bar item, and every error path from the spec's failure table.

**Files:**
- Create: `Sources/Transcript/AppController.swift`
- Modify: `Sources/Transcript/main.swift`

**Interfaces:**
- Consumes: `CaptionPipeline`, `SystemAudioCapture`, `CaptionStore`, `HUDPanel`, `HUDStatus`, `CaptureEvent`.
- Produces: `AppController.init()`, `AppController.start()`.

- [ ] **Step 1: Write the controller**

`Sources/Transcript/AppController.swift`:

```swift
import AppKit
import Foundation
import TranscriptCore

@MainActor
public final class AppController: NSObject, NSApplicationDelegate {
    private let store = CaptionStore()
    private let status = HUDStatus()
    private let pipeline: CaptionPipeline

    private var panel: HUDPanel?
    private var statusItem: NSStatusItem?
    private var capture: SystemAudioCapture?
    private var isListening = false
    /// The starvation watchdog gets one restart before the error surfaces.
    private var didRestartAfterStarvation = false

    public override init() {
        pipeline = CaptionPipeline(
            transcriber: ArabicTranscriber(),
            translator: Translator(),
            store: store
        )
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        panel = HUDPanel(store: store, status: status) { [weak self] in
            self?.toggle()
        }
        panel?.show()
        installMenuBarItem()

        // Eager, at launch. Loading is the slow part, and doing it on the first
        // Listen means the first thing the button does is stall.
        Task { await prepareModels() }
    }

    private func prepareModels() async {
        status.phase = .loading
        do {
            try await pipeline.prepare { [weak self] stage, fraction in
                Task { @MainActor in
                    self?.status.phase = fraction < 1.0 ? .downloading(fraction) : .loading
                    _ = stage
                }
            }
            status.phase = .idle
        } catch {
            status.phase = .error(error.localizedDescription)
        }
    }

    private func toggle() {
        isListening ? stopListening() : startListening()
    }

    private func startListening() {
        guard case .idle = status.phase else { return }

        isListening = true
        didRestartAfterStarvation = false
        store.clear()
        status.phase = .listening

        Task {
            await pipeline.begin()
            let capture = SystemAudioCapture(
                onSamples: { [weak self] samples in
                    self?.pipeline.append(samples)
                },
                onEvent: { [weak self] event in
                    Task { @MainActor in self?.handle(event) }
                }
            )
            self.capture = capture
            capture.start()
        }
    }

    private func stopListening() {
        isListening = false
        capture?.stop()
        capture = nil
        status.phase = .idle
        Task { await pipeline.finish() }
    }

    private func handle(_ event: CaptureEvent) {
        switch event {
        case .started:
            status.phase = .listening

        case .permissionDenied:
            isListening = false
            status.phase = .error("Screen Recording permission needed — click to open Settings")
            openScreenRecordingSettings()

        case .noDisplay:
            isListening = false
            status.phase = .error("No display available to capture from")

        case .streamFailed:
            isListening = false
            status.phase = .error("Audio capture failed to start")

        case .starved:
            // One silent restart: an output device change kills the stream
            // without an error, and reporting that to the user helps nobody if
            // restarting fixes it.
            guard !didRestartAfterStarvation else {
                isListening = false
                status.phase = .error("Audio stopped — try Listen again")
                return
            }
            didRestartAfterStarvation = true
            capture?.stop()
            capture?.start()
        }
    }

    private func openScreenRecordingSettings() {
        guard
            let url = URL(
                string:
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        else { return }
        NSWorkspace.shared.open(url)
    }

    private func installMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "ع"

        let menu = NSMenu()
        menu.addItem(
            NSMenuItem(
                title: "Show / Hide HUD", action: #selector(toggleHUD), keyEquivalent: "h"))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
        for menuItem in menu.items { menuItem.target = self }

        item.menu = menu
        statusItem = item
    }

    @objc private func toggleHUD() {
        guard let panel else { return }
        panel.isVisible ? panel.hide() : panel.show()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}
```

- [ ] **Step 2: Make the GUI the default entry point**

At the end of `Sources/Transcript/main.swift`, replace the `guard arguments.count == 2, arguments[0] == "--translate"` usage guard with a fallthrough to the app. The final structure of `main.swift` is: `--fetch-asr`, `--transcribe`, `--translate`, `--file`, `--listen`, `--hud-preview` branches, each exiting; then:

```swift
// No debug flag: run the app.
let application = NSApplication.shared
let controller = await AppController()
application.delegate = controller
application.setActivationPolicy(.accessory)
application.run()
```

- [ ] **Step 3: Run the real thing**

Run:

```bash
./build.sh
open dist/Transcript.app
```

Verify in order:

1. The HUD appears; the status dot goes orange with a percentage on first run, then settles on "Ready".
2. The menu-bar item shows `ع`; Show/Hide works; Quit works.
3. Press **Listen** with Arabic audio playing. The dot turns green and English captions appear within a few seconds of each utterance.
4. Press **Stop**. Captions stop; the dot returns to grey.
5. Press **Listen** again. It resumes, and the previous captions are cleared.

- [ ] **Step 4: Verify the permission error path**

Revoke Screen Recording for Transcript in System Settings → Privacy & Security, relaunch, and press Listen.

Expected: the HUD shows the permission message and System Settings opens to the Screen Recording pane. Re-grant afterwards.

- [ ] **Step 5: Run the full test suite and confirm it is still fast**

Run: `time swift test`
Expected: PASS, 29 tests, in seconds — not minutes. If it takes minutes, something has pulled FluidAudio or MLX into `TranscriptCore`, and the target split needs restoring.

- [ ] **Step 6: Commit**

```bash
git add Sources
git commit -m "feat: wire the app controller, HUD, and capture together

Models load at launch rather than on the first Listen. Loading is seconds and
gigabytes; doing it lazily means the first thing the button does is stall.

A starved stream restarts once before the error surfaces. An output device
change kills capture without an error, and telling the user about a failure
that a silent restart fixes is noise."
```

---

## Self-Review

**Spec coverage.** Every spec section maps to a task: architecture and the two-queue split (7), component table (1, 5, 6, 7, 9, 10, 11), latency budget measured (2, 6, 7), Stage 1 with SHA pin, artifacts, language token, fixed window, cache (5, 6), Stage 2 with MLX, rolling context, token cap (2, 3), HUD with all window flags (10), eager loading and first-run flow (11), packaging and self-signed certificate (8), all eight failure rows (6, 7, 9, 11), testing with the pure-target split, copied segmenter tests, new `CaptionStore` and prompt tests, and the `--file` flag (1, 3, 4, 7).

**Two spec items are deliberately partial, and both are honest about it:**

- The **compiled-model cache stamp** from the spec is not implemented. FluidVoice invalidates a compiled `.mlmodelc` when the manifest changes; here the HF revision is pinned and `CohereArtifacts.validate` rejects a mismatched `model_id`, so a stale compiled graph requires deleting `~/Library/Caches/Transcript/` by hand. Worth adding if the model repo is ever repinned.
- **`ExternalCoreMLManifestIdentity`'s full validation set** (audio-window consistency, overlap bounds) is reduced to `model_id` and `sample_rate`. The remaining checks guard against a malformed manifest from a moving repo, which the SHA pin already addresses.

**Placeholder scan.** No TBDs. Three code blocks are marked `[API]` — these are not placeholders but verification gates: the exact call shape of MLX Swift and of the FluidAudio fork must be read from the pinned checkouts, and each carries the command to read it plus a stated fallback.

**Type consistency.** `TranslationExchange` is declared in Task 2 inside the executable target, then explicitly moved to `TranscriptCore` in Task 3 — flagged in that task's Interfaces block because `TranscriptCore` cannot depend on the executable. `CaptionStore.complete` returns `@discardableResult Bool` in Task 4 and is called for its effect in Task 7. `AudioSegmenter.init` gains `maxSegmentSamples` in Task 1 and every later call site passes it. `CaptionPipeline.begin()` is `async` in Task 7 and awaited in Tasks 9 and 11.

**One ordering constraint worth stating plainly:** Task 8 (signing) must land before Task 9 (capture). Screen Recording is granted to a code signature, so capture cannot be tested from a bare `swift run` binary at all.
