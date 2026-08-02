import XCTest

@testable import AynCore

final class DownloadedFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DownloadedFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    private func write(_ bytes: Int, named name: String = "weights.bin") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(repeating: 0, count: bytes).write(to: url)
        return url
    }

    func testAFileOfTheExpectedSizeIsPresent() throws {
        let url = try write(2048)

        XCTAssertEqual(DownloadedFile.state(at: url, expecting: 2048), .present)
    }

    func testAFileThatIsNotThereIsMissing() {
        let url = directory.appendingPathComponent("never-written.bin")

        XCTAssertEqual(DownloadedFile.state(at: url, expecting: 2048), .missing)
    }

    /// The case that matters: a download cut short answers 200 and lands a file
    /// that is real but short. Distinguished from missing so the error can say
    /// which it was — one is a first run, the other is a corrupt cache.
    func testAShortFileIsTheWrongSizeRatherThanMissing() throws {
        let url = try write(1000)

        XCTAssertEqual(DownloadedFile.state(at: url, expecting: 2048), .wrongSize(actual: 1000))
    }

    func testAFileLongerThanExpectedIsAlsoWrong() throws {
        let url = try write(4096)

        XCTAssertEqual(DownloadedFile.state(at: url, expecting: 2048), .wrongSize(actual: 4096))
    }

    /// An HTML error page saved to disk is a plausible zero-or-small file, and
    /// treating "exists" as "fine" is exactly what lets it be loaded as weights.
    func testAnEmptyFileIsNotAcceptedForANonEmptyDownload() throws {
        let url = try write(0)

        XCTAssertEqual(DownloadedFile.state(at: url, expecting: 2048), .wrongSize(actual: 0))
    }

    func testADirectoryIsNotAFile() throws {
        let url = directory.appendingPathComponent("weights.bin", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)

        XCTAssertEqual(
            DownloadedFile.state(at: url, expecting: 2048), .missing,
            "a directory where a file belongs is nothing to reuse, whatever it weighs")
    }
}
