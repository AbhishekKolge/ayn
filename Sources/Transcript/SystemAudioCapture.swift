import AVFoundation
import Foundation
import ScreenCaptureKit

public enum CaptureEvent: Equatable, Sendable {
    case started
    case permissionDenied
    case noDisplay
    case streamFailed
    /// Audio stopped arriving mid-session — an output device change or a wake
    /// from sleep. The caller restarts once before surfacing an error.
    case starved
}

/// Captures system output audio via ScreenCaptureKit.
///
/// A 2x2 video stream is configured because `SCStream` requires a display
/// filter; the frames are never read.
public final class SystemAudioCapture: NSObject, SCStreamDelegate, SCStreamOutput {
    /// No audio within this window means the stream never really started.
    private static let startTimeout: TimeInterval = 0.5
    /// Gap between buffers that counts as the stream having died silently.
    private static let starvationTimeout: TimeInterval = 3.0

    private let onSamples: ([Float]) -> Void
    private let onEvent: (CaptureEvent) -> Void

    private var stream: SCStream?
    private let converter = AudioFormatConverter()
    private var sawFirstBuffer = false
    private var lastBufferAt = Date()
    private var starvationTimer: Timer?

    public init(
        onSamples: @escaping ([Float]) -> Void,
        onEvent: @escaping (CaptureEvent) -> Void
    ) {
        self.onSamples = onSamples
        self.onEvent = onEvent
        super.init()
    }

    public func start() {
        sawFirstBuffer = false

        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) {
            [weak self] content, error in
            guard let self else { return }

            // A refused or revoked Screen Recording grant surfaces here rather
            // than at `startCapture`: the content query is what TCC gates.
            if error != nil {
                self.onEvent(.permissionDenied)
                return
            }
            guard let display = content?.displays.first else {
                self.onEvent(.noDisplay)
                return
            }

            let filter = SCContentFilter(
                display: display, excludingApplications: [], exceptingWindows: [])
            Task { await self.beginCapture(with: filter) }
        }

        // If no audio arrives promptly the stream never really started, and the
        // caller would otherwise wait forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startTimeout) { [weak self] in
            guard let self else { return }
            if self.sawFirstBuffer {
                self.onEvent(.started)
                self.beginStarvationWatch()
            } else {
                self.stop()
                self.onEvent(.streamFailed)
            }
        }
    }

    public func stop() {
        starvationTimer?.invalidate()
        starvationTimer = nil
        stream?.stopCapture()
        stream = nil
    }

    private func beginCapture(with filter: SCContentFilter) async {
        let configuration = SCStreamConfiguration()
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale.max)
        configuration.showsCursor = false
        configuration.capturesAudio = true
        configuration.sampleRate = 48000
        configuration.channelCount = 2

        do {
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: .global())
            try await stream.startCapture()
            self.stream = stream
        } catch {
            onEvent(.permissionDenied)
        }
    }

    private func beginStarvationWatch() {
        lastBufferAt = Date()
        starvationTimer?.invalidate()
        starvationTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) {
            [weak self] _ in
            guard let self else { return }
            guard Date().timeIntervalSince(self.lastBufferAt) > Self.starvationTimeout else {
                return
            }
            self.stop()
            self.onEvent(.starved)
        }
    }

    public func stream(
        _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        sawFirstBuffer = true
        lastBufferAt = Date()

        guard sampleBuffer.isValid, let buffer = sampleBuffer.asPCMBuffer else { return }
        guard let samples = try? converter?.samples(from: buffer), !samples.isEmpty else { return }
        onSamples(samples)
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        stop()
        onEvent(.streamFailed)
    }
}

// https://developer.apple.com/documentation/screencapturekit/capturing_screen_content_in_macos
// For Sonoma updated to https://developer.apple.com/forums/thread/727709
extension CMSampleBuffer {
    var asPCMBuffer: AVAudioPCMBuffer? {
        try? self.withAudioBufferList { audioBufferList, _ -> AVAudioPCMBuffer? in
            guard let absd = self.formatDescription?.audioStreamBasicDescription else { return nil }
            guard
                let format = AVAudioFormat(
                    standardFormatWithSampleRate: absd.mSampleRate,
                    channels: absd.mChannelsPerFrame
                )
            else { return nil }
            return AVAudioPCMBuffer(
                pcmFormat: format, bufferListNoCopy: audioBufferList.unsafePointer)
        }
    }
}
