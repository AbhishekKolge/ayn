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
        ).data(using: .utf8)!)
} catch {
    FileHandle.standardError.write("error: \(error.localizedDescription)\n".data(using: .utf8)!)
    exit(1)
}
