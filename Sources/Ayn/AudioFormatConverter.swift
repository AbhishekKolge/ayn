import AVFoundation

/// Converts capture buffers into the 16 kHz mono Float32 samples the ASR model
/// expects.
///
/// The `AVAudioConverter` is created once and reused: rebuilding it per buffer
/// would reset the resampler's internal state and introduce artefacts at every
/// buffer seam.
public final class AudioFormatConverter {
    public enum ConversionError: Error {
        case converterUnavailable
        case outputBufferAllocationFailed
        case conversionFailed(NSError?)
        case channelDataUnavailable
    }

    public static let targetSampleRate: Double = 16_000

    private let targetFormat: AVAudioFormat
    private var converter: AVAudioConverter?

    public init?() {
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Self.targetSampleRate,
                channels: 1,
                interleaved: false
            )
        else { return nil }
        self.targetFormat = format
    }

    public func samples(from buffer: AVAudioPCMBuffer) throws -> [Float] {
        guard buffer.frameLength > 0 else { return [] }

        let sourceFormat = buffer.format
        if sourceFormat == targetFormat, let channel = buffer.floatChannelData {
            return Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
        }

        if converter == nil || converter?.inputFormat != sourceFormat {
            let created = AVAudioConverter(from: sourceFormat, to: targetFormat)
            created?.downmix = sourceFormat.channelCount > 1
            created?.primeMethod = .none
            converter = created
        }
        guard let converter else { throw ConversionError.converterUnavailable }

        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            throw ConversionError.outputBufferAllocationFailed
        }

        var conversionError: NSError?
        var consumed = false
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            defer { consumed = true }
            inputStatus.pointee = consumed ? .noDataNow : .haveData
            return consumed ? nil : buffer
        }

        guard status != .error else { throw ConversionError.conversionFailed(conversionError) }
        guard let channel = output.floatChannelData else {
            throw ConversionError.channelDataUnavailable
        }

        return Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
    }
}
