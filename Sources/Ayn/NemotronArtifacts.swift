import AynCore
import Foundation

/// The subset of Nemotron's `metadata.json` this app reads.
public struct NemotronMetadata: Decodable {
    public let sampleRate: Int
    public let chunkMs: Int?
    public let maxAudioSamples: Int?

    private enum CodingKeys: String, CodingKey {
        case sampleRate = "sample_rate"
        case chunkMs = "chunk_ms"
        case maxAudioSamples = "max_audio_samples"
    }
}

/// Downloads and validates the Nemotron Speech 3.5 CoreML pipeline.
///
/// Same shape as `CohereArtifacts`, against a different repository. The two
/// stay separate rather than sharing a generic fetcher because what makes a
/// bundle valid differs: Cohere's manifest carries a prompt template this app
/// rewrites, Nemotron's carries a chunk size and a language dictionary it does
/// not.
public enum NemotronArtifacts {
    public enum ArtifactError: LocalizedError {
        case missingEntries([String])
        case metadataUnreadable(URL)
        case unexpectedSampleRate(expected: Int, actual: Int)

        public var errorDescription: String? {
            switch self {
            case let .missingEntries(entries):
                return "Model files missing: \(entries.joined(separator: ", "))"
            case let .metadataUnreadable(url):
                return "Could not read the model metadata at \(url.path)"
            case let .unexpectedSampleRate(expected, actual):
                return "Unexpected sample rate \(actual) Hz. Expected \(expected) Hz."
            }
        }
    }

    static let owner = "BarathwajAnandan"

    /// The streaming bundle, not the offline one. Offline is 6-bit and decodes
    /// a whole utterance at once, which is the shape this app already has from
    /// Cohere; the point of running Nemotron at all is the 320 ms streaming
    /// path, and that bundle is int8.
    static let repo = "nemotron-3.5-asr-streaming320-int8-CoreML"
    static let revision = "main"
    static let expectedSampleRate = 16_000
    static let metadataFileName = "metadata.json"

    /// `joint` and `joint_decision` are both listed because the loader accepts
    /// either and this bundle ships both; a bundle missing one still loads.
    static let requiredEntries = [
        metadataFileName,
        "preprocessor.mlpackage",
        "encoder.mlpackage",
        "decoder.mlpackage",
        "joint.mlpackage",
        "joint_decision.mlpackage",
        "tokenizer.model",
    ]

    /// Files whose absence is not an error, for bundles that ship only one of
    /// the two joint graphs.
    static let optionalEntries: Set<String> = ["joint.mlpackage", "joint_decision.mlpackage"]

    public static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ayn/\(repo)", isDirectory: true)
    }

    /// Downloads anything missing, validates the result, returns the directory.
    public static func ensurePresent(progress: @escaping (Double) -> Void) async throws -> URL {
        let directory = cacheDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        if missingEntries(at: directory).isEmpty {
            do {
                try validate(at: directory)
                progress(1.0)
                return directory
            } catch {
                // Everything the cache should hold is there and something about
                // it is wrong — a transfer that ended early under a 200 leaves a
                // file that exists and is short. Falling through to the download
                // is what repairs it: the fetch compares each file against the
                // size the tree API reports and replaces only the ones that do
                // not match. Giving up here instead is what made a corrupt cache
                // permanent, since every later launch took this same path and
                // failed the same way.
                Log.write(
                    "cache present but invalid (\(error.localizedDescription)) — refetching")
            }
        }

        // Optional entries are fetched too — they are only optional in the
        // sense that a repository need not carry them.
        for entry in requiredEntries {
            do {
                try await HuggingFaceDownload.fetch(
                    owner: owner,
                    repo: repo,
                    revision: revision,
                    entries: [entry],
                    into: directory,
                    progress: { _ in }
                )
            } catch where optionalEntries.contains(entry) {
                continue
            }
            progress(
                Double(requiredEntries.firstIndex(of: entry)! + 1) / Double(requiredEntries.count))
        }

        try validate(at: directory)
        return directory
    }

    public static func loadMetadata(at directory: URL) throws -> NemotronMetadata {
        let url = directory.appendingPathComponent(metadataFileName, isDirectory: false)
        guard let data = try? Data(contentsOf: url) else {
            throw ArtifactError.metadataUnreadable(url)
        }
        return try JSONDecoder().decode(NemotronMetadata.self, from: data)
    }

    /// The languages the bundle's runtime prompt accepts, for checking that
    /// `auto` and `ar` are among them before trusting the gate.
    public static func promptLanguages(at directory: URL) -> [String] {
        let url = directory.appendingPathComponent(metadataFileName, isDirectory: false)
        guard
            let data = try? Data(contentsOf: url),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let dictionary = json["prompt_dictionary"] as? [String: Any]
        else {
            return []
        }
        return dictionary.keys.sorted()
    }

    private static func missingEntries(at directory: URL) -> [String] {
        requiredEntries.filter {
            !optionalEntries.contains($0)
                && !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    private static func validate(at directory: URL) throws {
        let missing = missingEntries(at: directory)
        guard missing.isEmpty else { throw ArtifactError.missingEntries(missing) }

        // The loader needs one of the two joint graphs, not both.
        let joints = optionalEntries.filter {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
        guard !joints.isEmpty else {
            throw ArtifactError.missingEntries(Array(optionalEntries).sorted())
        }

        let metadata = try loadMetadata(at: directory)
        guard metadata.sampleRate == expectedSampleRate else {
            throw ArtifactError.unexpectedSampleRate(
                expected: expectedSampleRate, actual: metadata.sampleRate)
        }
    }
}
