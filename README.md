# Transcript

A macOS HUD that captions live calls in English from system audio, for
conversations in Arabic — Modern Standard or dialect.

Everything runs on device. Audio and text never leave the machine.

## Requirements

- macOS 15 or later, Apple Silicon
- **Xcode Metal Toolchain.** Xcode 26 does not install it by default, and
  without it MLX has no shaders: the app builds, launches, and then fails on
  first inference with `Failed to load the default metallib`.

      xcodebuild -downloadComponent MetalToolchain

- ~7 GB of disk for the two models, downloaded on first launch
- Screen Recording permission. This is how macOS gates system-audio capture;
  the microphone is never opened.

## Build

    ./build.sh

Produces `dist/Transcript.app`.

The build goes through `xcodebuild`, not `swift build`. mlx-swift's own README
states that SwiftPM on the command line cannot compile the Metal shaders, and
the failure is silent at build time — only `xcodebuild` emits
`mlx-swift_Cmlx.bundle`. `build.sh` checks for the metallib and refuses to
produce an app without it.

### Signing

`build.sh` signs with a self-signed certificate named `Transcript Signing`.
Create it once in Keychain Access → Certificate Assistant → Create a
Certificate, as a **Code Signing**, **Self Signed Root** certificate.

Without it the build falls back to ad-hoc signing, which changes identity on
every rebuild — so macOS re-asks for Screen Recording each time.

Override the name with `TRANSCRIPT_SIGNING_IDENTITY`.

## Running

Launch `dist/Transcript.app`. It has no Dock icon; look for **ع** in the menu
bar. The HUD appears bottom-centre and can be dragged anywhere.

Both models load and warm at launch, which takes a while the first time. The
status dot goes green when it is listening.

## How it works

    SCStream (system audio, 48 kHz stereo)
      └─> 16 kHz mono
           └─> segmented at 600 ms silence boundaries
                └─> Cohere Transcribe (CoreML, ANE) → Arabic text
                     └─> Qwen3 8B (MLX) → English
                          └─> three rolling caption lines

Decode and translation run on separate queues so a slow translation never
stalls audio capture. Measured end to end: 3.67 s to process 16.4 s of audio,
about 1.9 s of lag behind each utterance.

## Debug entry points

Every layer above the segmenter needs either permissions or gigabytes of
weights to reach, so each stage has a way in that skips the ones below it.

    Transcript --translate "<arabic>" [model-id]   translation only
    Transcript --transcribe <audio>                Arabic transcript only
    Transcript --file <audio> [model-id]           full pipeline, no capture
    Transcript --listen                            full pipeline, captions to stdout
    Transcript --hud-preview                       window only, fake captions
    Transcript --fetch-asr                         download and validate the speech model

The optional `model-id` accepts either a Hugging Face repository or a path to a
locally converted MLX model.

## Models

**Speech**: `BarathwajAnandan/cohere-transcribe-03-2026-CoreML-6bit`, ~1.4 GB,
run through FluidAudio's `CohereTranscribeAsrManager`. Arabic is forced by
substituting the manifest prompt template's language token with `<|ar|>`.

**Translation**: `mlx-community/Qwen3-8B-4bit`, ~4.7 GB, chosen by measurement.
14B pages on a 16 GB machine — the first translation swung between 35 s and
112 s across identical runs while steady state stayed fast. 4B fits easily but
mistranslates person and idiom. 8B gets those right and still beats real time.

Aya Expanse was the original choice and does not load: the only 4-bit MLX
conversion lacks LayerNorm biases that mlx-swift-lm's `CohereModel` expects, and
Command R7B fails with `Unsupported model type: cohere2`.

## Tests

    swift test

The tested logic lives in `TranscriptCore`, which imports neither FluidAudio nor
MLX nor AppKit. That isolation is what keeps the suite at under a tenth of a
second instead of triggering a CoreML build.
