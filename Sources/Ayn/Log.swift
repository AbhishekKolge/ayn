import AynCore
import Foundation

/// Appends to `~/Library/Logs/Ayn.log`.
///
/// The app is launched from Finder, where stdout and stderr go nowhere, so a
/// GUI-side failure is otherwise invisible. Every debug flag prints to stderr
/// instead; this exists for the path that has no terminal.
enum Log {
    /// The file is append-only and the app is meant to run for hours, so it
    /// needs a ceiling. Three lines per caption is roughly 150 KB an hour —
    /// days of captioning before this is reached — but "roughly never" is not
    /// the same as bounded, and this is the only thing the app leaves on disk
    /// that grows.
    private static let maximumBytes = 5 * 1024 * 1024

    private static let file: LogFile = {
        let directory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return LogFile(
            url: directory.appendingPathComponent("Ayn.log"), maximumBytes: maximumBytes)
    }()

    private static let queue = DispatchQueue(label: "dev.abhishek.ayn.log")

    static func write(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) \(message)"
        // The queue is the serialisation `LogFile` does not do for itself, and
        // the only thing in the process that touches the file.
        queue.async { file.append(line) }
    }
}
