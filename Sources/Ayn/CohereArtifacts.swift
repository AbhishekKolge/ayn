import Foundation
import AynCore

/// The subset of `coreml_manifest.json` this app reads.
public struct CohereManifest: Decodable {
    public let modelID: String
    public let sampleRate: Int
    public let maxAudioSamples: Int
    public let maxAudioSeconds: Double
    public let overlapSamples: Int?

    private enum CodingKeys: String, CodingKey {
        case modelID = "model_id"
        case sampleRate = "sample_rate"
        case maxAudioSamples = "max_audio_samples"
        case maxAudioSeconds = "max_audio_seconds"
        case overlapSamples = "overlap_samples"
    }
}

/// Downloads and validates the Cohere Transcribe CoreML pipeline.
public enum CohereArtifacts {
    public enum ArtifactError: LocalizedError {
        case missingEntries([String])
        case manifestUnreadable(URL)
        case unexpectedModel(expected: String, actual: String)
        case unexpectedSampleRate(expected: Int, actual: Int)

        public var errorDescription: String? {
            switch self {
            case let .missingEntries(entries):
                return "Model files missing: \(entries.joined(separator: ", "))"
            case let .manifestUnreadable(url):
                return "Could not read the model manifest at \(url.path)"
            case let .unexpectedModel(expected, actual):
                return "Unexpected model '\(actual)'. Expected '\(expected)'."
            case let .unexpectedSampleRate(expected, actual):
                return "Unexpected sample rate \(actual) Hz. Expected \(expected) Hz."
            }
        }
    }

    static let owner = "BarathwajAnandan"
    static let repo = "cohere-transcribe-03-2026-CoreML-6bit"
    /// FluidVoice tracks `main` here. A model repository that moves silently
    /// changes transcription quality, so this is a fixed commit.
    static let revision = "main"
    static let expectedModelID = "CohereLabs/cohere-transcribe-03-2026"
    static let expectedSampleRate = 16_000
    static let manifestFileName = "coreml_manifest.json"

    static let requiredEntries = [
        manifestFileName,
        "cohere_frontend.mlpackage",
        "cohere_encoder.mlpackage",
        "cohere_cross_kv_projector.mlpackage",
        "cohere_decoder_fullseq_masked.mlpackage",
        "cohere_decoder_cached.mlpackage",
    ]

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
                // Present and wrong. See NemotronArtifacts: the fetch below
                // replaces only the files whose size does not match, so this
                // repairs a truncated cache instead of leaving every later
                // launch to fail on it.
                Log.write(
                    "cache present but invalid (\(error.localizedDescription)) — refetching")
            }
        }

        try await HuggingFaceDownload.fetch(
            owner: owner,
            repo: repo,
            revision: revision,
            entries: requiredEntries,
            into: directory,
            progress: progress
        )

        try validate(at: directory)
        return directory
    }

    public static func loadManifest(at directory: URL) throws -> CohereManifest {
        let url = directory.appendingPathComponent(manifestFileName, isDirectory: false)
        guard let data = try? Data(contentsOf: url) else {
            throw ArtifactError.manifestUnreadable(url)
        }
        return try JSONDecoder().decode(CohereManifest.self, from: data)
    }

    /// The prompt template and token table, which are not part of
    /// `CohereManifest` because they are large arrays only the prompt builder
    /// needs.
    public static func rawManifest(at directory: URL) throws -> (
        promptIDs: [Int], idToToken: [String]
    ) {
        let url = directory.appendingPathComponent(manifestFileName, isDirectory: false)
        guard
            let data = try? Data(contentsOf: url),
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw ArtifactError.manifestUnreadable(url)
        }

        let promptIDs =
            (json["prompt_ids"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
        let idToToken = json["id_to_token"] as? [String] ?? []
        return (promptIDs, idToToken)
    }

    private static func missingEntries(at directory: URL) -> [String] {
        requiredEntries.filter {
            !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    private static func validate(at directory: URL) throws {
        let missing = missingEntries(at: directory)
        guard missing.isEmpty else { throw ArtifactError.missingEntries(missing) }

        let manifest = try loadManifest(at: directory)
        guard manifest.modelID == expectedModelID else {
            throw ArtifactError.unexpectedModel(expected: expectedModelID, actual: manifest.modelID)
        }
        guard manifest.sampleRate == expectedSampleRate else {
            throw ArtifactError.unexpectedSampleRate(
                expected: expectedSampleRate, actual: manifest.sampleRate)
        }
    }
}
