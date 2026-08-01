import AVFoundation
import AynCore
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
    /// Gap between buffers that counts as the stream having died silently.
    ///
    /// Generous, because silence still delivers buffers but a paused video plus
    /// a quiet room can be sparse, and restarting a healthy stream is worse
    /// than waiting a little longer to notice a dead one.
    private static let starvationTimeout: TimeInterval = 15.0

    private let onSamples: ([Float]) -> Void
    private let onEvent: (CaptureEvent) -> Void

    private var stream: SCStream?
    private let converter = AudioFormatConverter()
    private var sawFirstBuffer = false
    private var lastBufferAt = Date()

    /// Timers are queue-based rather than `Timer`/`DispatchQueue.main`.
    ///
    /// Both of those need the main run loop, and in the headless `--listen`
    /// path the Swift concurrency executor is blocked inside `RunLoop.main.run()`
    /// so neither ever fires — the start check silently never ran. A dispatch
    /// source on a private queue has no such dependency and behaves the same
    /// under `NSApplication.run`.
    private let timerQueue = DispatchQueue(label: "dev.abhishek.ayn.capture-timers")
    private var starvationTimer: DispatchSourceTimer?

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
            // Cancel the start timeout before reporting: it is a fallback for
            // a stream that fails silently, and letting it fire afterwards
            // overwrites a precise error ("permission denied") with a vague one
            // ("failed to start") a half second later.
            if let error {
                Log.write("SCShareableContent error: \(error.localizedDescription)")
                self.stop()
                self.onEvent(.permissionDenied)
                return
            }
            guard let display = content?.displays.first else {
                self.stop()
                self.onEvent(.noDisplay)
                return
            }

            Log.write("SCShareableContent returned \(content?.displays.count ?? 0) display(s)")
            let filter = SCContentFilter(
                display: display, excludingApplications: [], exceptingWindows: [])
            Task { await self.beginCapture(with: filter) }
        }

    }

    public func stop() {
        starvationTimer?.cancel()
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
            Log.write("SCStream startCapture returned")

            // Started is started. Waiting to see a buffer first treats a quiet
            // moment as a failure, and a quiet moment is exactly when someone
            // presses Listen — before the other person has started talking.
            // Real failures arrive through `didStopWithError`, and a stream
            // that dies mid-call is caught by the starvation watch.
            onEvent(.started)
            beginStarvationWatch()
        } catch {
            Log.write("SCStream startCapture threw: \(error.localizedDescription)")
            stop()
            onEvent(.permissionDenied)
        }
    }

    private func beginStarvationWatch() {
        lastBufferAt = Date()
        starvationTimer?.cancel()

        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard Date().timeIntervalSince(self.lastBufferAt) > Self.starvationTimeout else {
                return
            }
            self.stop()
            self.onEvent(.starved)
        }
        starvationTimer = timer
        timer.resume()
    }

    public func stream(
        _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        lastBufferAt = Date()

        guard sampleBuffer.isValid, let buffer = sampleBuffer.asPCMBuffer else { return }

        // Logged once. A transcript that is clean from a file and garbled from
        // the same audio captured live means the capture changed the signal,
        // and the format it arrives in is the first suspect: reading
        // interleaved stereo as planar yields exactly that kind of garble.
        if !sawFirstBuffer {
            sawFirstBuffer = true
            let format = buffer.format
            Log.write(
                "capture format: \(format.sampleRate)Hz ch=\(format.channelCount) "
                    + "interleaved=\(format.isInterleaved) frames=\(buffer.frameLength)")
        }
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
