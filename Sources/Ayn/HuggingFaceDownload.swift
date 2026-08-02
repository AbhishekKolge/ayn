import AynCore
import Foundation

/// A minimal Hugging Face repository fetcher.
///
/// FluidAudio's downloader only accepts its own closed `Repo` enum of
/// `FluidInference/*` repositories, and FluidVoice's general one is GPLv3, so
/// neither can fetch this model. What is actually needed is small: list a tree,
/// download the blobs.
enum HuggingFaceDownload {
    enum DownloadError: LocalizedError {
        case listingFailed(String, Int)
        case fileFailed(String, Int)
        case malformedListing(String)
        case truncated(String, expected: Int, actual: Int)

        var errorDescription: String? {
            switch self {
            case let .listingFailed(path, status):
                return "Could not list '\(path)' on Hugging Face (HTTP \(status))"
            case let .fileFailed(path, status):
                return "Could not download '\(path)' from Hugging Face (HTTP \(status))"
            case let .malformedListing(path):
                return "Hugging Face returned an unexpected listing for '\(path)'"
            case let .truncated(path, expected, actual):
                // Named rather than described as corruption: the next run
                // re-downloads it, so what the reader needs is which file and
                // that trying again is the answer.
                return
                    "'\(path)' downloaded incompletely (\(actual) bytes of \(expected)) — run again"
            }
        }
    }

    struct RemoteFile {
        let path: String
        let size: Int
    }

    /// Downloads every file under `entries` into `directory`, skipping any that
    /// are already on disk at the expected size.
    ///
    /// `entries` may name files or directories — `.mlpackage` is a directory,
    /// so listing recurses.
    static func fetch(
        owner: String,
        repo: String,
        revision: String,
        entries: [String],
        into directory: URL,
        progress: @escaping (Double) -> Void
    ) async throws {
        var files: [RemoteFile] = []
        for entry in entries {
            files.append(contentsOf: try await list(owner: owner, repo: repo, revision: revision, path: entry))
        }

        let total = files.reduce(0) { $0 + $1.size }
        var completed = 0

        for file in files {
            let destination = directory.appendingPathComponent(file.path)

            // Size is the cheap integrity check the HF tree API gives us for
            // free; a truncated or HTML-error-page download will not match.
            if DownloadedFile.state(at: destination, expecting: file.size) == .present {
                completed += file.size
                progress(total > 0 ? Double(completed) / Double(total) : 1.0)
                continue
            }

            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

            let url = URL(
                string:
                    "https://huggingface.co/\(owner)/\(repo)/resolve/\(revision)/\(encoded(file.path))"
            )!
            let (temporary, response) = try await URLSession.shared.download(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                throw DownloadError.fileFailed(file.path, status)
            }

            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)

            // The same check the loop opens with, applied to what this run just
            // wrote. Without it the size test only ever ran against files an
            // earlier run left behind: a transfer that ended early under a 200
            // was moved into place unexamined and loaded as weights, and the
            // next launch quietly re-downloaded it. The failure landed inside
            // CoreML, one layer below anything that could name the cause.
            if case .wrongSize(let actual) = DownloadedFile.state(
                at: destination, expecting: file.size)
            {
                throw DownloadError.truncated(file.path, expected: file.size, actual: actual)
            }

            completed += file.size
            progress(total > 0 ? Double(completed) / Double(total) : 1.0)
        }

        progress(1.0)
    }

    /// Recursively lists one path, returning the files beneath it.
    private static func list(
        owner: String,
        repo: String,
        revision: String,
        path: String
    ) async throws -> [RemoteFile] {
        let url = URL(
            string:
                "https://huggingface.co/api/models/\(owner)/\(repo)/tree/\(revision)/\(encoded(path))"
        )!
        let (data, response) = try await URLSession.shared.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        // A plain file has no tree listing; 404 here means `path` is the file.
        if status == 404 {
            return [RemoteFile(path: path, size: try await size(owner: owner, repo: repo, revision: revision, path: path))]
        }
        guard (200..<300).contains(status) else {
            throw DownloadError.listingFailed(path, status)
        }
        guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw DownloadError.malformedListing(path)
        }

        var files: [RemoteFile] = []
        for item in items {
            guard let itemPath = item["path"] as? String else { continue }
            let type = item["type"] as? String ?? "file"
            if type == "directory" {
                files.append(
                    contentsOf: try await list(
                        owner: owner, repo: repo, revision: revision, path: itemPath))
            } else {
                files.append(RemoteFile(path: itemPath, size: item["size"] as? Int ?? 0))
            }
        }
        return files
    }

    /// A single file's size, for the case where the tree API treated the path
    /// as a leaf rather than a directory.
    private static func size(
        owner: String, repo: String, revision: String, path: String
    ) async throws -> Int {
        let parent = (path as NSString).deletingLastPathComponent
        let url = URL(
            string:
                "https://huggingface.co/api/models/\(owner)/\(repo)/tree/\(revision)/\(encoded(parent))"
        )!
        let (data, _) = try await URLSession.shared.data(from: url)
        let items = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        return items.first { $0["path"] as? String == path }?["size"] as? Int ?? 0
    }

    private static func encoded(_ path: String) -> String {
        path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
    }
}
