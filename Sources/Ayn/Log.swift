import Foundation

/// Appends to `~/Library/Logs/Ayn.log`.
///
/// The app is launched from Finder, where stdout and stderr go nowhere, so a
/// GUI-side failure is otherwise invisible. Every debug flag prints to stderr
/// instead; this exists for the path that has no terminal.
enum Log {
    private static let url: URL = {
        let directory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("Ayn.log")
    }()

    private static let queue = DispatchQueue(label: "dev.abhishek.ayn.log")

    /// The file is append-only and the app is meant to run for hours, so it
    /// needs a ceiling. Three lines per caption is roughly 150 KB an hour —
    /// days of captioning before this is reached — but "roughly never" is not
    /// the same as bounded, and this is the only thing the app leaves on disk
    /// that grows.
    private static let maximumBytes = 5 * 1024 * 1024

    static func write(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) \(message)\n"
        queue.async {
            guard let data = line.data(using: .utf8) else { return }
            truncateIfOversized()
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// Starts the file again rather than rotating it. What is here is a trail
    /// for a failure that has just happened; there is no reason to keep two
    /// generations of it, and a second file would double the ceiling this
    /// exists to impose.
    ///
    /// Called on the log queue, which is the only thing that touches the file.
    private static func truncateIfOversized() {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
        guard let size, size > maximumBytes else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
