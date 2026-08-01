import XCTest

@testable import AynCore

final class LogFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("LogFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func url(_ name: String = "Ayn.log") -> URL {
        directory.appendingPathComponent(name)
    }

    private func contents(of url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    func testWritesToAFileThatDoesNotExistYet() {
        let target = url()
        let log = LogFile(url: target, maximumBytes: 1024)

        log.append("first")

        XCTAssertEqual(contents(of: target), "first\n")
    }

    func testAppendsRatherThanReplacingWhileUnderTheCeiling() {
        let target = url()
        let log = LogFile(url: target, maximumBytes: 1024)

        log.append("first")
        log.append("second")

        XCTAssertEqual(contents(of: target), "first\nsecond\n")
    }

    func testStartsOverOnceTheFileIsPastItsCeiling() {
        let target = url()
        // Small enough that one line of padding crosses it.
        let log = LogFile(url: target, maximumBytes: 32)

        log.append(String(repeating: "x", count: 64))
        XCTAssertGreaterThan(contents(of: target).count, 32, "precondition: the file is oversized")

        log.append("after")

        XCTAssertEqual(
            contents(of: target), "after\n",
            "past the ceiling the file restarts rather than rotating, so only the newest line remains")
    }

    func testTheLineThatCrossesTheCeilingIsKept() {
        let target = url()
        let log = LogFile(url: target, maximumBytes: 32)

        // The check runs before the write, so a line arriving at an oversized
        // file is the line that survives — the trail starts again from it
        // rather than being dropped along with what it replaced.
        log.append(String(repeating: "x", count: 64))
        log.append("the reason the log was being read")

        XCTAssertEqual(contents(of: target), "the reason the log was being read\n")
    }

    func testAFileExactlyAtTheCeilingIsLeftAlone() {
        let target = url()
        let padding = String(repeating: "x", count: 15)  // 15 + newline = 16
        let log = LogFile(url: target, maximumBytes: 16)

        log.append(padding)
        log.append("kept")

        XCTAssertEqual(
            contents(of: target), "\(padding)\nkept\n",
            "the ceiling is a maximum, not a threshold to restart at")
    }
}
