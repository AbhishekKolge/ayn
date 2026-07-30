import AppKit
import Foundation
import TranscriptCore


// Debug entry points, kept for the life of the project: every layer above the
// segmenter needs either permissions or gigabytes of weights to reach, so
// without these the only way to test a change is a live call.
let arguments = Array(CommandLine.arguments.dropFirst())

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
        store.complete(index: 2, text: "He said he would drop by after lunch.")
        store.beginSegment(index: 3)

        application.run()
    }
}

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

if arguments.first == "--listen" {
    let store = await CaptionStore()
    let pipeline = CaptionPipeline(
        transcriber: ArabicTranscriber(),
        translator: Translator(),
        store: store
    )
    pipeline.logTimings = true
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

    // `RunLoop.run()` returns immediately when the loop has no input sources,
    // and at this point it has none: the starvation timer is only attached once
    // capture starts. Without something holding it open the process falls
    // straight through and the 0.5 s start check never fires. This timer does
    // nothing except keep the loop alive so the main queue keeps being drained.
    Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in }
    RunLoop.main.run()
}

if arguments.count >= 2, arguments[0] == "--file" {
    do {
        let store = await CaptionStore()
        let pipeline = CaptionPipeline(
            transcriber: ArabicTranscriber(),
            translator: arguments.count >= 3 ? Translator(modelID: arguments[2]) : Translator(),
            store: store
        )
        pipeline.logTimings = true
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

if arguments.isEmpty {
    // No debug flag: run the app.
    await MainActor.run {
        let application = NSApplication.shared
        let controller = AppController()
        application.delegate = controller
        application.setActivationPolicy(.accessory)
        application.run()
    }
    exit(0)
}

guard arguments.count >= 2, arguments[0] == "--translate" else {
    print(
        """
        usage:
          Transcript                        run the app
          Transcript --translate "<arabic>" [model-id]
          Transcript --transcribe <audio>
          Transcript --file <audio> [model-id]
          Transcript --listen
          Transcript --hud-preview
          Transcript --fetch-asr
        """)
    exit(2)
}

// The optional model id is for comparing candidates without a rebuild; the
// default is the one the app ships with.
let translator = arguments.count >= 3
    ? Translator(modelID: arguments[2])
    : Translator()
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
        ).data(using: .utf8)!)
} catch {
    FileHandle.standardError.write("error: \(error.localizedDescription)\n".data(using: .utf8)!)
    exit(1)
}
