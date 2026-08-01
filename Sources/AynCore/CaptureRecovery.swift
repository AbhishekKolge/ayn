import Foundation

/// What system-audio capture reports about itself.
public enum CaptureEvent: Equatable, Sendable {
    case started
    case permissionDenied
    case noDisplay
    case streamFailed
    /// Audio stopped arriving mid-session — an output device change or a wake
    /// from sleep. The caller restarts once before surfacing an error.
    case starved
}

/// What the app should do about it.
public enum CaptureResponse: Equatable, Sendable {
    case listening
    case restart
    case fail(String)
    /// The one failure the user can act on directly, so it is worth taking them
    /// there rather than only naming it.
    case failAndOpenSettings(String)
}

/// Decides how many times a starving capture stream is worth restarting.
///
/// Lives apart from the delegate that acts on it because the rule is a rule —
/// one silent restart per session — and the delegate is AppKit, which a test
/// cannot drive. Holding the budget here also stops it being a loose `Bool`
/// among the window and the status item.
public struct CaptureRecovery {
    private var restartUsed = false

    public init() {}

    /// A new Listen, and a fresh restart to spend.
    public mutating func beginSession() {
        restartUsed = false
    }

    public mutating func response(to event: CaptureEvent) -> CaptureResponse {
        switch event {
        case .started:
            return .listening

        case .permissionDenied:
            return .failAndOpenSettings("Screen Recording permission needed")

        case .noDisplay:
            return .fail("No display available to capture from")

        case .streamFailed:
            return .fail("Audio capture failed to start")

        case .starved:
            // An output device change kills the stream without an error, and
            // reporting that to the user helps nobody if restarting fixes it.
            //
            // Spent for the session rather than until the next success: a
            // stream that starves again after a clean restart is one where
            // restarting is not the answer, and trying forever would hide that
            // behind an interface that looks like it is working.
            guard !restartUsed else {
                return .fail("Audio stopped — try Listen again")
            }
            restartUsed = true
            return .restart
        }
    }
}
