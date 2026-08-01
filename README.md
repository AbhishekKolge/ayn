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

- ~7 GB of disk — half of it weights, half the Neural Engine's compile cache.
  See [Disk](#disk).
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

Nothing is shown before the utterance ends. There was a live preview once —
Cohere re-decoded the open segment on a 1.2 s timer and translated the guess, so
dimmed text appeared while the speaker was still going. It was removed. The
models are single-slot actors and the preview went through both, so while anyone
was talking they ran at close to a full duty cycle producing text that the real
caption was about to overwrite; a cut arriving mid-tick waited out a decode and
a translation it had no use for. A guess costs the caption behind it more than
the guess is worth.

The caption itself is still written out rather than dropped in whole. A caption
is twenty tokens and takes most of a second, which was a second of blank screen
followed by a sentence at once, so the tokens go to the screen as they generate,
throttled to about 12 updates a second. This is not a guess — the utterance is
over and the Arabic is decoded — so it is drawn like any other caption and moves
into the settled lines unchanged when the last token lands.

What is left is the decode. Only a streaming recogniser removes it: under
`AYN_ASR=nemotron` the decode at the cut measures 0.02-0.03 s against Cohere's
0.4-0.8 s on the same clips, because the audio was consumed as it arrived and
the cut only asks for the transcript. That work did not get cheaper, it moved
into the seconds the speaker was talking anyway.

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

It is roughly three lines per caption, or about 150 KB an hour of continuous
speech, and it starts over at 5 MB. Rotating it would keep two generations of
something nobody reads twice.

## Disk

About 7 GB, in three places, none of them the app bundle. Measured after a
first run with the default backend:

| where | size | what |
| ----- | ---- | ---- |
| `~/Library/Caches/Ayn/` | 1.5 GB | the speech model, as downloaded |
| `~/.cache/huggingface/hub/` | 2.1 GB | the translation model, as downloaded |
| `~/Library/Caches/dev.abhishek.ayn/com.apple.e5rt.e5bundlecache/` | 3.5 GB | the speech model compiled for the Neural Engine |

The third is the surprising one, and this app does not write it. CoreML
compiles the Cohere graph for the ANE on first load and keeps the result —
larger than the model it came from — under the app's cache container. That
compile is the 15 s the first decode used to cost, so the cache is what stops
it being paid again.

It is keyed by model and by macOS build, not by session, so it is paid once
rather than per call: `com.apple.e5rt.e5bundlecache/<build>/<model hash>/`. A
macOS update changes the key, and the next launch compiles a fresh tree under
the new one.

The old tree does not survive that. CoreML removes the builds it is no longer
running the next time it loads a model — planting a tree under a made-up build
and then decoding one fixture leaves the cache with only the current build,
every time. So the ceiling here is one build's worth, not one per update, and
the app needs no cleanup of its own. This paragraph previously said the
opposite; it was reasoning about how a cache keyed by build must behave rather
than watching what this one does.

Any of these three directories can still be removed by hand to reclaim the
space; the app re-downloads or re-compiles what it needs on the next launch,
slowly.

`AYN_ASR=nemotron` adds 668 MB of weights and ~130 MB of compiled bundles on
top of the above rather than in place of it, since selecting a backend does not
remove the other one.

Nothing here grows with the length of a call. The log does, and it is capped at
5 MB.

## Memory over a long call

Everything the pipeline holds is bounded by construction: three caption lines,
two exchanges of translation context, one 6 s segment, one 4096-sample VAD
window. The KV cache is built fresh per translation and released with it.

Two things were not. The first was the queues between the stages: `AsyncStream`
buffers without limit by default, so a consumer that falls behind is a queue
that grows for as long as the call lasts, and the audio queue holds samples at
64 KB a second. They are capped now — about five seconds of audio, four segments
waiting to decode, four waiting to translate. Over the cap the oldest goes,
which is the one whose caption is furthest from being live anyway, and the
pipeline retires its index so the status dot does not spin for the rest of the
session waiting on a caption that was thrown away. A dropped segment is a line
in the log; a run of dropped audio is two, when it started and what it cost.

`--file` is the exception and holds everything. It feeds its slices as fast as
it can copy them rather than in real time, so every queue fills at once, and a
debug path that quietly decodes less than it was handed is worse than one that
buffers a file whose own length is already the bound. `AYN_QUEUE_DROP=1` puts
the caps back: on 185 s of concatenated fixtures it keeps 6 segments of the 35
that path otherwise captions, and logs the 170 s it dropped to get there.

The second is MLX's buffer pool. MLX does not return
freed buffers to the system — it pools them for reuse — and the pool's ceiling
defaults to the overall memory limit, itself 1.5x the device's recommended
working set. On a 16 GB machine that is a licence to hold most of the machine.
Measured on one caption-length translation it parks 273 MB and keeps it.

`MLXBufferPool` caps it at 64 MB at startup, which costs nothing: 256 MB, 64 MB
and 2 MB all translated the same sentence in 0.53 s. Recycling is worth little
at batch one. `AYN_MLX_CACHE_MB` re-runs that experiment without a rebuild, and
`--translate` prints the pool alongside its timings.

This matters here because of what the model choice already established — the
weights only stay resident on a machine with room to spare, and a pool growing
beside them is what takes that room away.

Measured end to end, since every number above is an argument that something is
bounded rather than evidence that it is: 60.3 minutes of Arabic audio through
`--file`, which decodes and translates every segment rather than dropping any,
is 714 decodes and 717 translations in 399 s. Resident memory sampled every two
seconds stays between 477 and 846 MB for the length of the run with no trend in
either direction, and falls to 276 MB once the queues drain — weights and
working set, which is where it began. Nothing accumulated across 717
translations.

The 6.1 GB peak in that run's first seconds is `--file` reading the whole hour
in before it feeds any of it, which is the buffering exception above rather than
anything capture does.

What it could not show is the shape a call actually has. Feeding faster than the
audio arrives is what fits an hour of speech into seven minutes, and it is also
what pressures the queues in a way no call does. `AYN_FILE_REALTIME=1` feeds the
same file at the cadence capture delivers, which costs the hour but is the only
way to ask the question honestly:

| the same hour of audio | wall clock | translations | resident, steady |
| --- | --- | --- | --- |
| as fast as it copies, caps off | 399 s | 717 | 477-846 MB |
| as fast as it copies, caps on | 3.53 s | 5 | — |
| at a call's speed, caps on | 3619.40 s | 720 | 162-238 MB |

The middle row is the copy loop defeating the caps rather than the caps
misbehaving: audio arrives faster than any decoder could consume it, so the
queues are permanently full and almost everything is correctly thrown away. It
is why `--file` turns them off by default, and why it could never answer the
question underneath.

An hour of captioning holds under 240 MB and does not trend upward across it —
226 MB averaged over the third ten minutes, 178 MB over the sixth. The queues
stay near empty because the pipeline is not close to being the slow part: a 6 s
utterance costs about a second to decode and translate, so nothing accumulates
to drop, and **the caps never engaged once in 720 captions**. They are
insurance against a stall, not a thing the app relies on to keep up.

What remains unmeasured is capture itself — ScreenCaptureKit delivering the
audio rather than a file standing in for it. Everything above the capture
callback is now an hour of evidence.

## Tests

    swift test

The tested logic lives in `AynCore`, which imports neither FluidAudio nor
MLX nor AppKit. That isolation is what keeps the suite itself at under a tenth
of a second, and what lets a change to the tested code be rechecked without
recompiling anything that needs CoreML.

It does not make a cold `swift test` cheap. SwiftPM builds every target in the
package, not only the ones the tests link, so a clean checkout pays for MLX and
FluidAudio and the executable before it runs a single test — 77 s here with the
dependency clones already cached. The isolation is worth having for the
edit-test loop, which is where the time would otherwise go; it is not a way out
of the first build.

CI runs both on every push and pull request, on macOS because nothing in this
package builds anywhere else. It also fails the build on a compiler warning:
several of them become errors under the Swift 6 language mode, and finding that
out during the migration is worse than finding it out now.
