import Foundation

/// Appends to `~/Library/Logs/Transcript.log`.
///
/// The app is launched from Finder, where stdout and stderr go nowhere, so a
/// GUI-side failure is otherwise invisible. Every debug flag prints to stderr
/// instead; this exists for the path that has no terminal.
enum Log {
    private static let url: URL = {
        let directory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("Transcript.log")
    }()

    private static let queue = DispatchQueue(label: "dev.abhishek.transcript.log")

    static func write(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) \(message)\n"
        queue.async {
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}
