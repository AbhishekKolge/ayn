import Foundation

/// An append-only text file with a ceiling.
///
/// The app is meant to run for the length of a call, so the one thing it leaves
/// on disk that grows with use needs a bound. This is that bound, separated
/// from where the file lives and what goes in it so that the ceiling can be
/// exercised against a temporary file rather than the real log.
public struct LogFile {
    private let url: URL
    private let maximumBytes: Int

    public init(url: URL, maximumBytes: Int) {
        self.url = url
        self.maximumBytes = maximumBytes
    }

    /// Appends `line` and a newline, starting the file over first if what is
    /// already there is past the ceiling.
    ///
    /// Not synchronised: the caller owns the serialisation, because the caller
    /// is what knows whether it has one queue or several.
    public func append(_ line: String) {
        guard let data = "\(line)\n".data(using: .utf8) else { return }
        truncateIfOversized()
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    /// Starts the file again rather than rotating it. What is here is a trail
    /// for a failure that has just happened; there is no reason to keep two
    /// generations of it, and a second file would double the ceiling this
    /// exists to impose.
    ///
    /// Runs before the write rather than after, so the line that finds the file
    /// oversized is the line the new file starts with — the arriving reason is
    /// worth more than the history it replaces.
    private func truncateIfOversized() {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
        guard let size, size > maximumBytes else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
