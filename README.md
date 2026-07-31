# Ayn

A macOS HUD that captions live calls in English from system audio, for
conversations in Arabic — Modern Standard or dialect.

Named for ع (`ayn`), the letter it wears in the menu bar.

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

Produces `dist/Ayn.app`.

The build goes through `xcodebuild`, not `swift build`. mlx-swift's own README
states that SwiftPM on the command line cannot compile the Metal shaders, and
the failure is silent at build time — only `xcodebuild` emits
`mlx-swift_Cmlx.bundle`. `build.sh` checks for the metallib and refuses to
produce an app without it.

### Signing

`build.sh` signs with a self-signed certificate named `Ayn Signing`.
Create it once in Keychain Access → Certificate Assistant → Create a
Certificate, as a **Code Signing**, **Self Signed Root** certificate.

Without it the build falls back to ad-hoc signing, which changes identity on
every rebuild — so macOS re-asks for Screen Recording each time.

Override the name with `AYN_SIGNING_IDENTITY`.

## Running

Launch `dist/Ayn.app`. It has no Dock icon; look for **ع** in the menu
bar. The HUD appears bottom-centre and can be dragged anywhere.

Both models load and warm at launch, which takes a while the first time. The
status dot goes green when it is listening.

## How it works

    SCStream (system audio, 48 kHz stereo)
      └─> 16 kHz mono
           └─> Silero VAD marks the end of each utterance (6 s hard cap)
                └─> Cohere Transcribe (CoreML, ANE) → text, language as spoken
                     └─> anything but Arabic speech dropped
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

Only Arabic is captioned. English on the call, laughter and other non-speech
produce no line. This costs nothing: the decoder is asked which language it
heard rather than told, so English arrives in Latin script and a character
filter drops it before translation.

Telling it was the mistake. With both language slots forced to `<|ar|>` the
decoder does not merely lean Arabic, it asserts the audio is Arabic and invents
Arabic to match — spoken English came back as fluent, grammatical, unrelated
sentences that no filter downstream could distinguish from speech. `<|unklang|>`
costs about one letter of one proper noun across three FLEURS `ar_eg` clips.

A sentence mixing Arabic and English is kept, since dropping it would lose the
Arabic in it. Set `AYN_ARABIC_ONLY=0` to caption everything the decoder returns.

## Debug entry points

Every layer above the segmenter needs either permissions or gigabytes of
weights to reach, so each stage has a way in that skips the ones below it.

    Ayn --translate "<arabic>" [model-id]   translation only
    Ayn --transcribe <audio>                Arabic transcript only
    Ayn --file <audio> [model-id]           full pipeline, no capture
    Ayn --listen                            full pipeline, captions to stdout
    Ayn --hud-preview                       window only, fake captions
    Ayn --fetch-asr                         download and validate the speech model

The optional `model-id` accepts either a Hugging Face repository or a path to a
locally converted MLX model.

## Models

**Speech**: `BarathwajAnandan/cohere-transcribe-03-2026-CoreML-6bit`, ~1.4 GB,
run through FluidAudio's `CohereTranscribeAsrManager`. The manifest prompt
template's two language slots are substituted with `<|unklang|>`, so the
decoder reports the language it heard instead of being handed one.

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

`~/Library/Logs/Ayn.log` records stage timings and capture events. It
deliberately contains no transcript text: the app exists so that call contents
stay on the machine, and writing them to a log file quietly undoes that.

## Tests

    swift test

The tested logic lives in `AynCore`, which imports neither FluidAudio nor
MLX nor AppKit. That isolation is what keeps the suite at under a tenth of a
second instead of triggering a CoreML build.
