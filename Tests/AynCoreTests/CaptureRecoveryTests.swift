import XCTest

@testable import AynCore

final class CaptureRecoveryTests: XCTestCase {
    func testAStartedStreamIsListening() {
        var recovery = CaptureRecovery()
        XCTAssertEqual(recovery.response(to: .started), .listening)
    }

    func testDeniedPermissionSendsTheUserToSettings() {
        var recovery = CaptureRecovery()

        guard case .failAndOpenSettings = recovery.response(to: .permissionDenied) else {
            return XCTFail("permission is the one failure the user can act on directly")
        }
    }

    func testTheOtherStartupFailuresJustStop() {
        var recovery = CaptureRecovery()

        guard case .fail = recovery.response(to: .noDisplay),
            case .fail = recovery.response(to: .streamFailed)
        else {
            return XCTFail("neither is recoverable by restarting")
        }
    }

    /// An output device change kills the stream without an error, and telling
    /// the user about it helps nobody if restarting fixes it.
    func testTheFirstStarvationRestartsSilently() {
        var recovery = CaptureRecovery()

        XCTAssertEqual(recovery.response(to: .starved), .restart)
    }

    func testTheSecondStarvationSurfacesAnError() {
        var recovery = CaptureRecovery()

        XCTAssertEqual(recovery.response(to: .starved), .restart)
        guard case .fail = recovery.response(to: .starved) else {
            return XCTFail("a restart that did not fix it must not be tried forever")
        }
    }

    func testTheRestartBudgetIsPerSession() {
        var recovery = CaptureRecovery()
        _ = recovery.response(to: .starved)

        recovery.beginSession()

        XCTAssertEqual(
            recovery.response(to: .starved), .restart,
            "pressing Listen again is a new session and gets its own restart")
    }

    /// The budget is spent for the session, not until the next success: a
    /// stream that starves, restarts cleanly, and then starves again an hour
    /// later reports an error rather than restarting a second time.
    func testASuccessfulRestartDoesNotRefillTheBudget() {
        var recovery = CaptureRecovery()

        XCTAssertEqual(recovery.response(to: .starved), .restart)
        XCTAssertEqual(recovery.response(to: .started), .listening)

        guard case .fail = recovery.response(to: .starved) else {
            return XCTFail("a restarted stream that starves again is not silently restarted")
        }
    }
}
