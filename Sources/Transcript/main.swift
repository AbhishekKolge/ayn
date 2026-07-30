import Foundation
import TranscriptCore

// Debug entry points, kept for the life of the project: every layer above the
// segmenter needs either permissions or gigabytes of weights to reach, so
// without these the only way to test a change is a live call.
let arguments = Array(CommandLine.arguments.dropFirst())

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

guard arguments.count >= 2, arguments[0] == "--translate" else {
    print("usage: Transcript --translate \"<arabic text>\" [model-id]")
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
