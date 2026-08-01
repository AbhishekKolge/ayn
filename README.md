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

Neither model is the bottleneck, and two things that are not inference used to
cost more than either.

The first is contention. The recogniser and the translator are each an actor —
one slot — and the live preview goes through both. While anyone is talking the
preview loop runs at close to a full duty cycle, so a cut arriving mid-tick
waited out a decode and a translation for a guess that the settled caption was
about to replace. The preview now stands aside: it does not start a tick while
a settled caption is in flight, and a tick already running drops its result the
moment a cut happens.

The second is that the translation was invisible until it was finished. A
caption is twenty tokens and still takes most of a second, which was a second
of blank screen followed by a whole sentence at once. It is now drawn as it
generates, throttled to about 12 updates a second, into the same line the
preview uses — so the settled caption replaces it in place when it lands.

What is left is the decode, and only a streaming recogniser removes it. Under
`AYN_ASR=nemotron` the decode at the cut measures 0.02-0.03 s against Cohere's
0.4-0.8 s on the same clips, because the audio was consumed as it arrived and
the cut only asks for the transcript. That work did not get cheaper, it moved:
it is spread across the seconds the speaker was talking rather than paid at the
end. The same move is what makes the preview affordable, since reading a running
transcript costs nothing where re-decoding the open segment costs a decode per
tick and grows with the square of the utterance.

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

`AYN_ASR=cohere|nemotron` selects the speech model for all of them, including
the app itself. Cohere is the default.

## Models

**Speech**: `BarathwajAnandan/cohere-transcribe-03-2026-CoreML-6bit`, ~1.4 GB,
run through FluidAudio's `CohereTranscribeAsrManager`. The manifest prompt
template's two language slots are substituted with `<|unklang|>`, so the
decoder reports the language it heard instead of being handed one.

**Speech, alternative**:
`BarathwajAnandan/nemotron-3.5-asr-streaming320-int8-CoreML`, ~700 MB, selected
with `AYN_ASR=nemotron`. It decodes in 320 ms chunks, which is what lets the
live preview read a running transcript instead of re-decoding the open segment,
and its prompt dictionary carries `auto`, so it can be asked which language it
heard rather than told — the same property the Cohere path is edited to have.

It is not the default. On the FLEURS clips in `fixtures/` it is about twice as
fast and clearly less accurate:

| clip | audio  | Cohere | Nemotron |
| ---- | ------ | ------ | -------- |
| ar1  | 12.7 s | 1.68 s | 0.86 s   |
| ar2  | 10.9 s | 1.58 s | 0.77 s   |
| ar3  | 11.6 s | 1.65 s | 0.85 s   |

It writes 1755 as الفاسبعمائة خمسة وخمسين, returns ومع هذا as وما هذا, drops
sentence punctuation, and closes an otherwise correct ar2 with a decoder loop —
الأولي الأول الأول الأول الأولى. A loop in the tail of a good sentence is worse
than one that is the whole output, because `ArabicGate` only catches the second.
English comes back as English under both, so the language gate itself holds
either way.

Its CoreML graph also writes one `E5RT encountered an STL exception … zero shape
error` to stdout per utterance, from the zero-length slice the final padded
chunk produces. It is noise rather than a failure — the transcript is complete —
but it lands on stdout, so `--transcribe` under this backend is not clean enough
to pipe.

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
