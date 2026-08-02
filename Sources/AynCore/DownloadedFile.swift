import Foundation

/// Whether a file on disk is the one that was asked for.
public enum FileState: Equatable, Sendable {
    case present
    case missing
    /// There is a file, and it is not the right one. Kept apart from `missing`
    /// so the difference between a first run and a corrupt cache survives into
    /// the error.
    case wrongSize(actual: Int)
}

/// Decides whether a downloaded file can be trusted, by the only cheap measure
/// the Hugging Face tree API hands over: its size.
///
/// Weak as integrity checks go — it cannot tell a corrupt file from a correct
/// one of the same length — but it catches what actually goes wrong here. A
/// transfer cut short lands a real file that is short, and an error page saved
/// where weights belong is a few hundred bytes rather than a gigabyte. Neither
/// is caught by asking whether the path exists, which is what the app used to
/// ask.
public enum DownloadedFile {
    public static func state(at url: URL, expecting size: Int) -> FileState {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let attributes else { return .missing }

        // A directory has a size too, and it is never the size of the file that
        // belongs at this path. Nothing to reuse either way.
        if (attributes[.type] as? FileAttributeType) == .typeDirectory { return .missing }

        guard let actual = attributes[.size] as? Int else { return .missing }
        return actual == size ? .present : .wrongSize(actual: actual)
    }
}
