# Arabic → English caption HUD

A macOS HUD overlay that listens to system audio, transcribes Arabic speech
on-device, translates it to English on-device, and shows the English as rolling
captions. Built for following live calls where participants speak Egyptian,
Gulf, Levantine, and Yemeni Arabic.

Everything runs locally. Nothing leaves the machine.

## Confirmed constraints

- macOS 15+, **arm64 only**. Both models need the Neural Engine / unified memory.
- **System audio only.** No microphone capture, so no echo cancellation, no
  audio mixing, and no `NSMicrophoneUsageDescription`.
- **English output only**, as rolling captions. No Arabic shown, no scrollback.
- **Fully local.** No network at runtime beyond first-run model downloads.
- **Not stealthed.** A normal window, visible to screen sharing and screenshots.
- Target hardware: Apple M5, 16 GB, macOS 26.5.

## Why this shape

The speaker mix — Egyptian, Saudi, Emirati, Lebanese, Yemeni — is the hardest
possible spread for a single speech model. Whisper's `task=translate` collapses
on Yemeni and Khaleeji dialect, which is barely represented in its training
data, so a one-model audio-to-English pipeline was rejected.

A two-stage pipeline puts dialect handling where a model is good at it: a
multilingual ASR produces Arabic text, then an LLM translates. The LLM sees
idiom as text and has room to reason about register; the speech model only has
to hear.

Cohere Transcribe is the ASR because it supports Arabic, runs 6-bit on the ANE,
and is already packaged as a CoreML pipeline.

Aya Expanse was chosen as the translator for the same reason — Cohere's own
multilingual model, Arabic among its 23 flagship languages — and it does not
load. The only 4-bit MLX conversion lacks LayerNorm biases that mlx-swift-lm's
`CohereModel` expects, and Command R7B fails earlier with "Unsupported model
type: cohere2", so the whole Cohere family is out on this runtime. Gemma 3 4B's
4-bit repository is the multimodal variant and its attention shapes do not match
the text-only model.

**Qwen3 8B is the translator**, settled by measurement rather than preference.
14B does not fit: with the ASR resident it pushes a 16 GB machine into paging,
and the first translation swung between 35 s and 112 s across identical runs
while steady state stayed fast. 4B fits easily and is quickest but mistranslates
person and idiom. 8B is correct on the test set and still beats real time.

Arabic-native models would likely be better — SILMA-9B and Fanar-1-9B are gemma2,
ALLaM-7B is llama, all architectures the runtime supports — but none ship a
4-bit MLX conversion, so using one means converting it first.

## Architecture

One SwiftPM executable, one process. No Electron, no sidecar, no IPC.

```
SCStream (system audio, 48 kHz stereo)
  └─> AudioFormatConverter        → 16 kHz mono Float
       └─> AudioSegmenter          → cuts on 600 ms silence, ≤15 s segments
            └─> ArabicTranscriber  → CohereTranscribeAsrManager, <|ar|> prompt token
                 └─> Translator    → Aya Expanse 8B via MLX, Arabic → English
                      └─> CaptionStore → HUD (3 rolling lines)
```

Decode and translation run as **two separate serial `AsyncStream` consumers**,
not one. A slow translation must not stall audio decoding. Segments carry a
monotonic index; `CaptionStore` drops any out-of-order arrival rather than
displaying scrambled captions.

### Components

| File | Origin | Responsibility |
|---|---|---|
| `SystemAudioCapture.swift` | copied from `undercover_v2/apps/sidecar` | `SCStream` system-audio capture, PCM buffers to a callback |
| `AudioFormatConverter.swift` | copied | 48 kHz stereo → 16 kHz mono Float |
| `AudioSegmenter.swift` | copied | silence-boundary segmentation, pure Foundation |
| `ArabicTranscriber.swift` | new | wraps `CohereTranscribeAsrManager`, artifact download + load |
| `Translator.swift` | new | MLX LLM load, prompt assembly, generation |
| `CaptionStore.swift` | new | `@Observable` 3-line ring buffer, ordering, in-flight state |
| `HUDPanel.swift` | new | `NSPanel` configuration |
| `HUDView.swift` | new | SwiftUI caption view |
| `AppController.swift` | new | lifecycle, permissions, model prep, start/stop |

`SystemAudioCapture` and `AudioFormatConverter` are lifted from undercover_v2
with their `ResponseHandler.send` JSON emissions replaced by Swift callbacks —
there is no stdio protocol here. `AudioSegmenter` is copied unchanged.

### Latency budget

Measured from the moment a speaker pauses:

| Stage | Cost |
|---|---|
| Trailing-silence detection | 600 ms (`AudioSegmenter.trailingSilenceSamples`) |
| Cohere decode on ANE | ~200–400 ms |
| Aya generation, ~30 tokens at ~25–35 tok/s | ~0.9–1.2 s |
| **Total** | **~1.7–2.2 s** |

Captions appear per utterance, a beat after each sentence ends — not streaming
mid-sentence. Cohere has no incremental decoder, the same constraint Parakeet
imposed in undercover_v2.

The throughput figures are estimates. The `--file` debug path (below) exists to
measure them, and the translator model is a one-line constant if Aya proves too
slow in practice.

## Stage 1 — ArabicTranscriber

`CohereTranscribeAsrManager` from FluidAudio, loaded with
`loadModels(from: directory, computeConfiguration: .aneSmall)`, then per segment
`transcribe(audioSamples:promptIDs:)`.

**Dependency pin.** `CohereTranscribeAsrManager` does not exist in upstream
FluidAudio. It lives only in the `altic-dev/FluidAudio` fork, branch
`B/cohere-coreml-asr`. Pin by commit SHA, not branch:

```swift
.package(
    url: "https://github.com/altic-dev/FluidAudio.git",
    revision: "edee7154e66d2196be896580c6c26ff81c2c528e"
)
```

That is the revision FluidVoice's own `Package.resolved` records. A branch
reference would let the fork move under us; the installing-packages rule against
floating versions applies to SwiftPM revisions too.

**Artifacts.** Downloaded from Hugging Face
`BarathwajAnandan/cohere-transcribe-03-2026-CoreML-6bit`, ~1.4 GB:
`coreml_manifest.json`, `cohere_frontend.mlpackage`, `cohere_encoder.mlpackage`,
`cohere_cross_kv_projector.mlpackage`,
`cohere_decoder_fullseq_masked.mlpackage`, `cohere_decoder_cached.mlpackage`.
Expected model id `CohereLabs/cohere-transcribe-03-2026`, sample rate 16 kHz.

FluidVoice pins that repo to `main`. This app pins a commit SHA instead — a
model repository that moves silently changes transcription quality.

**Language.** The Cohere decoder takes a prompt-token template with a language
slot. Arabic is `<|ar|>`. The template is read from the downloaded manifest at
load; the Arabic token id is resolved once and reused. There is no language
setting — this app is Arabic-only by construction.

**Fixed audio window.** The CoreML graph accepts a fixed sample count. Segments
are padded to `manifest.maxAudioSamples` before decode. `manifest.maxAudioSamples`
is read at load and the segmenter's maximum segment length is set from it rather
than hardcoded: if the window is shorter than 15 s, the segment cap drops to
match. A segment longer than the window would be silently truncated otherwise.

**Compiled-model cache.** A stamp file records the manifest identity that
produced the compiled `.mlmodelc`. A changed manifest invalidates it, forcing
recompilation rather than loading a stale graph.

## Stage 2 — Translator

MLX Swift (`mlx-swift-examples`: `MLXLLM`, `MLXLMCommon`), loaded in-process.
Model: Aya Expanse 8B, 4-bit, ~4.5 GB. With the ASR resident, peak memory is
roughly 6 GB.

The exact Hugging Face repository id for the 4-bit MLX conversion is resolved as
the first implementation step — it must be verified to exist and to load through
`MLXLLM` before the rest of the translator is built. If no maintained 4-bit MLX
build of Aya Expanse 8B exists, the fallback in preference order is Gemma 3 4B
then Qwen3 4B, both of which trade Arabic dialect quality for speed. The model id
is a single constant, so this substitution stays a one-line change.

Per segment the prompt is:

- A system prompt establishing the translator role: output English only, no
  notes, no transliteration, no commentary on the source.
- **Rolling context**: the previous 2 Arabic segments paired with their English
  translations. This costs almost nothing and fixes pronoun and topic continuity
  across sentence boundaries. With five dialects in one conversation it also
  helps the model settle on a consistent register.
- The current Arabic segment.

Generation uses `temperature: 0` and caps `maxTokens` at ~2.5× the Arabic token
count. The cap is load-bearing, not a nicety: ASR noise on a near-silent segment
can send a small model into a repetition loop, and an uncapped generation would
stall the caption queue behind it.

## HUD

A borderless `NSPanel`, not an `NSWindow`:

- `.nonactivatingPanel` — clicking it never steals focus from the call app.
- `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]`. This is the
  load-bearing one: calls run fullscreen, and without it the HUD disappears
  behind them.
- Level `.statusBar`; `isMovableByWindowBackground = true`; frame autosaved to
  `UserDefaults` so it reopens where it was left.
- Default position bottom-centre, ~640 pt wide, height grows to content.
- `LSUIElement = true`, so no Dock icon. A menu-bar item carries Show/Hide and
  Quit.

Content is an `NSVisualEffectView` HUD material with SwiftUI on top:

- Three rolling English lines, newest at the bottom, the older two dimmed.
  Nothing older is retained — there is no scrollback.
- One **Listen / Stop** toggle button.
- A status dot: idle · downloading (with percentage) · loading · listening ·
  error.
- A faint `…` beneath the last line while a segment is in flight. Without it a
  two-second gap is indistinguishable from a broken app.

**Model loading is eager, at app launch, not on first Listen.** Loading is the
slow part; prewarming is the entire reason undercover_v2 keeps a long-lived
manager.

**First run**, triggered by pressing Listen: Screen Recording permission prompt
→ Cohere artifacts (~1.4 GB) → Aya (~4.5 GB) → load. Progress appears in the
status area and the button stays disabled until ready. ~6 GB total, once.

## Packaging

The build must go through `xcodebuild`, not `swift build`. mlx-swift's own
README states that SwiftPM on the command line cannot compile the Metal shaders;
the resulting binary links and runs and then dies on first inference with
"Failed to load the default metallib". Only `xcodebuild` emits
`mlx-swift_Cmlx.bundle`. It additionally needs `-skipPackagePluginValidation`
(mlx-swift ships a CudaBuild plugin) and `-skipMacroValidation` (MLXHuggingFace
ships macros), both of which otherwise want interactive trust.

The Metal Toolchain is a separate Xcode component and is not installed by
default on Xcode 26: `xcodebuild -downloadComponent MetalToolchain`. Without it
the shaders silently do not compile.

SwiftPM emits a bare binary, but Screen Recording permission is keyed to a
bundle's code signature. `build.sh` therefore:

1. `xcodebuild -scheme Transcript -configuration Release`
2. Assembles `Transcript.app` — `Info.plist` with `CFBundleIdentifier`,
   `LSUIElement`, and no microphone usage description, since the mic is never
   touched.
3. `codesign`s with a **self-signed certificate**.

A stable signing identity is the point. Unsigned or ad-hoc means the signature
changes every build and macOS re-prompts for Screen Recording each time — the
pain FluidVoice's README documents. Create a `Transcript Signing` self-signed
certificate once via Keychain Access. The machine's existing `Chromium Signing`
certificate belongs to undercover_v2's cover identity and is not reused here.

## Failure handling

The governing rule: **one bad segment never kills the session.**

| Failure | Handling |
|---|---|
| Screen Recording not granted | Status reports it; button opens the Privacy pane via `x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture` |
| `SCStream` never delivers audio | 0.5 s watchdog carried over from undercover_v2 — no audio in 500 ms means the stream never really started |
| Buffers stop mid-session (output device change, wake from sleep) | Starvation watchdog restarts the stream once, then surfaces an error |
| Model download fails | Partial artifacts are kept; `missingEntries()` resumes on retry |
| Artifacts corrupt or manifest changed | Bundle-stamp mismatch wipes the directory and redownloads |
| Cohere throws on a segment | Drop the segment, log, continue |
| Translation exceeds token cap or fails | Retry once, then drop the line and show `⚠`. Falling back to raw Arabic helps nobody here |
| Segment arrives out of order | `CaptionStore` drops it |

## Testing

Keep undercover_v2's target split: a pure-Foundation target carrying the tested
logic, with no FluidAudio or MLX dependency, so `swift test` compiles in seconds
instead of triggering a CoreML build.

- `AudioSegmenterTests` is copied unchanged from undercover_v2; the segmenter it
  covers is unchanged.
- New unit tests cover `CaptionStore` (three-line ring buffer, out-of-order
  segments dropped, in-flight marker) and the translator's prompt builder
  (rolling-context assembly, token-cap arithmetic). Both are extracted as pure
  functions specifically so they are testable.
- `SCStream`, CoreML, and MLX are not unit-testable here.

**`--file <wav>` debug flag.** Injects audio directly into the segmenter,
bypassing `SCStream`. This makes the full ASR → translate chain runnable against
a known Arabic clip with no live call, and it is how the latency figures above
get measured and how Aya is compared against a smaller translator.

## Explicitly out of scope

- Microphone capture and audio mixing.
- Showing Arabic text, or any transcript scrollback or export.
- A settings UI. The translator model id and every threshold are constants.
- Screen-share invisibility / content protection.
- Any language other than Arabic.
- Cloud providers, API keys, analytics, auto-update.
