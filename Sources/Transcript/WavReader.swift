import AVFoundation

/// Reads an audio file into 16 kHz mono samples for the `--file` debug path.
public enum WavReader {
    public enum ReadError: LocalizedError {
        case unreadable(URL)
        case converterUnavailable

        public var errorDescription: String? {
            switch self {
            case let .unreadable(url):
                return "Could not read audio at \(url.path)"
            case .converterUnavailable:
                return "Could not create the audio converter."
            }
        }
    }

    public static func samples(at url: URL) throws -> [Float] {
        guard let file = try? AVAudioFile(forReading: url) else {
            throw ReadError.unreadable(url)
        }
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: AVAudioFrameCount(file.length)
            )
        else {
            throw ReadError.unreadable(url)
        }
        try file.read(into: buffer)

        guard let converter = AudioFormatConverter() else {
            throw ReadError.converterUnavailable
        }
        return try converter.samples(from: buffer)
    }
}
