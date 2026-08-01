import AppKit
import Foundation
import AynCore

/// Runs an async body to completion from synchronous code.
///
/// This file must stay free of top-level `await`. A single one turns the whole
/// file into one async task, and `NSApplication.run()` called from inside that
/// task occupies the MainActor executor forever: every `Task { @MainActor }`
/// the app enqueues afterwards is never scheduled. The symptom is nasty because
/// it looks like the app works — AppKit's event loop still delivers clicks, so
/// the window draws and buttons respond, while model loading silently never
/// starts and the status dot sits on its initial value.
func runBlocking(_ body: @escaping @Sendable () async -> Void) {
    /// Set from the task, read from the run loop, so it needs a lock.
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }

    let done = Flag()
    Task.detached {
        await body()
        done.set()
    }

    // Pumping the run loop rather than blocking on a semaphore. The work below
    // touches `CaptionStore`, which is @MainActor, so it has to run on the main
    // thread — and a semaphore wait here owns that thread and deadlocks against
    // the very hop it is waiting for. That deadlock is silent: no output, no
    // CPU, just a process that sits there. Running the loop keeps the main
    // queue draining, which is what lets those hops complete.
    while !done.isSet {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write("error: \(message)\n".data(using: .utf8)!)
    exit(1)
}

func note(_ message: String) {
    FileHandle.standardError.write("\(message)\n".data(using: .utf8)!)
}

// Debug entry points, kept for the life of the project: every layer above the
// segmenter needs either permissions or gigabytes of weights to reach, so
// without these the only way to test a change is a live call.
let arguments = Array(CommandLine.arguments.dropFirst())

// Before any entry point, because every one of them below reaches MLX and the
// pool's default ceiling is the whole machine.
MLXBufferPool.capped()

// MARK: - App

if arguments.isEmpty {
    // Top-level code runs on the main thread, so AppKit owns it directly and
    // the MainActor executor stays free for the app's own tasks.
    let application = NSApplication.shared
    let controller = MainActor.assumeIsolated { AppController() }
    application.delegate = controller
    application.setActivationPolicy(.accessory)
    application.run()
    exit(0)
}

// MARK: - HUD preview

if arguments.first == "--hud-preview" {
    // Exercises the window with fake captions, so layout and fullscreen
    // behaviour can be checked without models or permissions.
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)

    MainActor.assumeIsolated {
        let store = CaptionStore()
        let status = HUDStatus()
        status.phase = .listening

        let panel = HUDPanel(store: store, status: status, onToggle: {})
        panel.show()

        store.complete(index: 0, text: "Where are you going? I saw you at the market yesterday.")
        store.complete(index: 1, text: "The meeting was moved to four o'clock.")
        store.complete(index: 2, text: "He said he would drop by after lunch.")
        store.beginSegment(index: 3)
    }

    application.run()
    exit(0)
}

// MARK: - Model fetch

if arguments.first == "--fetch-asr" {
    runBlocking {
        do {
            switch SpeechBackend.selected {
            case .cohere:
                let directory = try await CohereArtifacts.ensurePresent { fraction in
                    note("download \(Int(fraction * 100))%")
                }
                let manifest = try CohereArtifacts.loadManifest(at: directory)
                let raw = try CohereArtifacts.rawManifest(at: directory)
                let ids = CoherePromptTemplate.promptIDs(
                    template: raw.promptIDs, idToToken: raw.idToToken)

                print("directory: \(directory.path)")
                print("model: \(manifest.modelID)")
                print("window: \(manifest.maxAudioSamples) samples (\(manifest.maxAudioSeconds)s)")
                print("prompt ids: \(raw.promptIDs) -> arabic: \(ids)")

            case .nemotron:
                let directory = try await NemotronArtifacts.ensurePresent { fraction in
                    note("download \(Int(fraction * 100))%")
                }
                let metadata = try NemotronArtifacts.loadMetadata(at: directory)
                let languages = NemotronArtifacts.promptLanguages(at: directory)

                print("directory: \(directory.path)")
                print("model: \(NemotronArtifacts.repo)")
                print("chunk: \(metadata.chunkMs.map { "\($0) ms" } ?? "from the bundle")")
                // Both have to be there for the language gate to hold: `auto`
                // so the decoder reports rather than assumes, `ar` so Arabic is
                // a language it knows at all.
                print(
                    "languages: \(languages.count)"
                        + " (auto: \(languages.contains("auto")), ar: \(languages.contains("ar")))")
            }
        } catch {
            fail(error.localizedDescription)
        }
    }
    exit(0)
}

// MARK: - Live capture, no window

if arguments.first == "--listen" {
    let store = MainActor.assumeIsolated { CaptionStore() }
    let pipeline = CaptionPipeline.app(store: store)
    pipeline.logTimings = true
    pipeline.onCaption = { index, english in
        print("[\(index)] \(english)")
    }

    runBlocking {
        do {
            try await pipeline.prepare { stage, fraction in
                note("\(stage) \(Int(fraction * 100))%")
            }
        } catch {
            fail(error.localizedDescription)
        }
        await pipeline.begin()
    }

    let capture = SystemAudioCapture(
        onSamples: { pipeline.append($0) },
        onEvent: { event in
            note("capture: \(event)")
            if event == .permissionDenied || event == .noDisplay || event == .streamFailed {
                exit(1)
            }
        }
    )
    capture.start()

    note("listening — ctrl-c to stop")

    // `RunLoop.run()` returns immediately when the loop has no input sources,
    // and at this point it has none. This timer does nothing except keep the
    // loop alive so the main queue keeps being drained.
    Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in }
    RunLoop.main.run()
    exit(0)
}

// MARK: - Full pipeline against a file

if arguments.count >= 2, arguments[0] == "--file" {
    let path = arguments[1]
    let modelID: String? = arguments.count >= 3 ? arguments[2] : nil

    runBlocking {
        do {
            let store = await CaptionStore()
            let pipeline = CaptionPipeline.app(modelID: modelID, store: store)
            pipeline.logTimings = true
            // The slices below are fed as fast as they can be copied, not in
            // real time, so every queue fills at once on a file longer than the
            // caps. A file is finite and this path exists to report faithfully
            // what the pipeline does with it, so it holds the whole thing.
            // `AYN_QUEUE_DROP=1` puts the caps back, which is the only way to
            // exercise them without a call that outruns the models.
            pipeline.dropsWhenBehind =
                ProcessInfo.processInfo.environment["AYN_QUEUE_DROP"] == "1"
            pipeline.onCaption = { index, english in
                print("[\(index)] \(english)")
            }

            try await pipeline.prepare { stage, fraction in
                note("\(stage) \(Int(fraction * 100))%")
            }

            let samples = try WavReader.samples(at: URL(fileURLWithPath: path))
            let started = Date()
            await pipeline.begin()

            // Feed in 100 ms slices so the segmenter sees the same frame cadence
            // a live stream produces, rather than one enormous buffer.
            let slice = AudioSegmenter.sampleRate / 10

            // `AYN_FILE_REALTIME=1` also feeds them at the cadence a live
            // stream produces, which is the only way to put the queues under a
            // call's pressure rather than a copy loop's. It costs the length of
            // the file to find out: an hour of audio takes an hour.
            let paced = ProcessInfo.processInfo.environment["AYN_FILE_REALTIME"] == "1"
            let pacer = SlicePacer(sliceSeconds: 0.1)
            let feedStarted = Date()

            for (index, offset) in stride(from: 0, to: samples.count, by: slice).enumerated() {
                if paced {
                    let wait = pacer.secondsToWait(
                        beforeSlice: index, elapsed: Date().timeIntervalSince(feedStarted))
                    if wait > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    }
                }
                pipeline.append(Array(samples[offset..<min(offset + slice, samples.count)]))
            }
            await pipeline.finish()

            note(
                String(
                    format: "pipeline %.2fs for %.1fs of audio",
                    Date().timeIntervalSince(started),
                    Double(samples.count) / Double(AudioSegmenter.sampleRate)))
        } catch {
            fail(error.localizedDescription)
        }
    }
    exit(0)
}

// MARK: - ASR only

if arguments.count == 2, arguments[0] == "--transcribe" {
    let path = arguments[1]
    runBlocking {
        do {
            let backend = SpeechBackend.selected
            let transcriber = backend.makeRecognizer()
            try await transcriber.load { fraction in
                note("asr \(Int(fraction * 100))%")
            }
            let samples = try WavReader.samples(at: URL(fileURLWithPath: path))
            let started = Date()
            let arabic = try await transcriber.transcribe(samples)
            print(arabic)
            note(
                String(
                    format: "%@ decode %.2fs for %.1fs of audio",
                    backend.rawValue,
                    Date().timeIntervalSince(started),
                    Double(samples.count) / Double(AudioSegmenter.sampleRate)))
        } catch {
            fail(error.localizedDescription)
        }
    }
    exit(0)
}

// MARK: - Translation only

if arguments.count >= 2, arguments[0] == "--translate" {
    let arabic = arguments[1]
    let modelID: String? = arguments.count >= 3 ? arguments[2] : nil

    runBlocking {
        // The optional model id is for comparing candidates without a rebuild;
        // the default is the one the app ships with.
        let translator = modelID.map { Translator(modelID: $0) } ?? Translator()
        let started = Date()
        do {
            try await translator.load { fraction in
                note("load \(Int(fraction * 100))%")
            }
            let loaded = Date()
            let english = try await translator.translate(arabic, context: [])
            let finished = Date()

            print(english)
            note(
                String(
                    format: "load %.1fs  translate %.2fs",
                    loaded.timeIntervalSince(started),
                    finished.timeIntervalSince(loaded)))
            // The one place the buffer pool is directly observable without a
            // call: one load, one generation, and the cap already applied.
            note(MLXBufferPool.description)
        } catch {
            fail(error.localizedDescription)
        }
    }
    exit(0)
}

print(
    """
    usage:
      Ayn                        run the app
      Ayn --translate "<arabic>" [model-id]
      Ayn --transcribe <audio>
      Ayn --file <audio> [model-id]
      Ayn --listen
      Ayn --hud-preview
      Ayn --fetch-asr

    AYN_ASR=cohere|nemotron selects the speech model for all of these.
    """)
exit(2)
