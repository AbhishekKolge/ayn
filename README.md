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

- ~6.5 GB of disk for the two models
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
           └─> Silero VAD marks the end of each utterance (6 s hard cap)
                └─> Cohere Transcribe (CoreML, ANE) → Arabic text
                     └─> Qwen3 4B (MLX) → English
                          └─> three rolling caption lines

Capture, decode, and translation run on separate queues so a slow translation
never stalls audio, but audio reaches the recogniser through a single ordered
consumer. That ordering is load-bearing: the segmenter and the VAD are both
stateful and capture delivers a buffer every few milliseconds, so parallel
delivery scrambles the audio and Cohere answers a greeting with "I'm
subscribing to this channel".

Measured warm: decode 0.4-0.8 s, translate 0.5-0.9 s. Lag is dominated by how
long the speaker keeps talking, since a caption cannot be produced until the
utterance ends.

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

**Translation**: `mlx-community/Qwen3-4B-Instruct-2507-4bit`, ~2.3 GB.

Chosen for residency, not quality. SILMA-9B is better Arabic and does not fit:
4.9 GB of weights plus the ASR pushed a 16 GB machine to 7.4 GB of 8 GB swap,
macOS evicted the weights between utterances, and every caption then paid ~15 s
to fault them back. A model that stays in memory beats a better one that does
not. With less running you can point `Translator.defaultModelID` at a locally
converted SILMA and get the dialect accuracy back.

Also rejected: Qwen3 14B (pages badly), the whole Cohere family including Aya
Expanse (does not load on mlx-swift-lm), and Qwen3-ASR streaming (slower and
less accurate than Cohere — kept on the `feat/streaming-asr` branch with
measurements).

**Utterance boundaries**: Silero VAD, via FluidAudio's `VadManager`. Energy
thresholds were tried three times and abandoned: loudness does not separate
speech from a busy room, and no constant works across devices.


## Logs

`~/Library/Logs/Transcript.log` records stage timings and capture events. It
deliberately contains no transcript text: the app exists so that call contents
stay on the machine, and writing them to a log file quietly undoes that.

## Tests

    swift test

The tested logic lives in `TranscriptCore`, which imports neither FluidAudio nor
MLX nor AppKit. That isolation is what keeps the suite at under a tenth of a
second instead of triggering a CoreML build.
