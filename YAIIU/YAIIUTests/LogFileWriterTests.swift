import XCTest
@testable import YAIIU

final class LogFileWriterTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("LogFileWriterTests-\(UUID().uuidString).log")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    func testAppendsAreNeverTruncatedAndResumeAfterRemoval() throws {
        let writer = LogFileWriter(fileURL: fileURL)
        for index in 0..<2_000 {
            writer.append(level: .info, category: "Test", message: String(format: "line-%04d", index))
        }
        // appendSync drains the serial queue, so all async appends are on disk.
        writer.appendSync(level: .info, category: "Test", message: "last")
        let lines = try String(contentsOf: fileURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2_001)
        XCTAssertTrue(lines[0].hasSuffix("line-0000"))

        writer.removeFile()
        writer.appendSync(level: .info, category: "Test", message: "fresh")
        let fresh = try String(contentsOf: fileURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(fresh.count, 1)
        XCTAssertTrue(fresh[0].hasSuffix("fresh"))
    }

    func testReadNewLinesResumesWaitsForCompleteLinesAndRestartsAfterRemoval() throws {
        var offset = 0
        func next() -> String? {
            LogFileWriter.readNewLines(of: fileURL, from: &offset).map { String(decoding: $0, as: UTF8.self) }
        }
        XCTAssertNil(next())
        try Data("alpha\nbra".utf8).write(to: fileURL)
        XCTAssertEqual(next(), "alpha\n")
        XCTAssertNil(next())
        try Data("alpha\nbravo\n".utf8).write(to: fileURL)
        XCTAssertEqual(next(), "bravo\n")
        XCTAssertNil(next())
        try Data("new\n".utf8).write(to: fileURL)
        XCTAssertEqual(next(), "new\n")
    }

    func testMergeKeepsNewestFirstWhenAnEntryArrivesLate() {
        func entry(_ second: TimeInterval) -> LogEntry {
            LogEntry(from: ParsedLogEntry(
                timestamp: Date(timeIntervalSince1970: second), level: .info, category: "Test", message: "\(second)"
            ))
        }
        let current = [entry(5), entry(3)]
        let seconds = { (entries: [LogEntry]) in entries.map(\.timestamp.timeIntervalSince1970) }
        XCTAssertEqual(seconds(LogViewerViewModel.merge([entry(6), entry(7)], into: current)), [7, 6, 5, 3])
        XCTAssertEqual(seconds(LogViewerViewModel.merge([entry(4), entry(6)], into: current)), [6, 5, 4, 3])
    }

    func testAppLogIsReadFromItsEndAndThenFollowed() throws {
        let earlier = (0..<60_000).map { String(format: "2026-12-01 10:00:00.000 [I] [App] line-%05d", $0) }
        try Data((earlier.joined(separator: "\n") + "\n").utf8).write(to: fileURL)
        let service = LogService(logFileURL: fileURL, backgroundLogFileURL: nil)
        service.log("new", level: .error, category: .app)

        var cursor = LogCursor()
        let entries = service.mergedLogEntries(after: &cursor)

        XCTAssertEqual(entries.suffix(2).map(\.message), ["line-59999", "new"])
        XCTAssertLessThan(entries.count, earlier.count)
        XCTAssertGreaterThan(entries.count, 40_000)
        // The line that was cut off is counted, but it is not an entry.
        XCTAssertEqual(service.getTotalLogCount(), entries.count + 1)

        XCTAssertTrue(service.mergedLogEntries(after: &cursor).isEmpty)
        service.log("newer", level: .error, category: .app)
        XCTAssertEqual(service.mergedLogEntries(after: &cursor).map(\.message), ["newer"])
    }

    func testBothLogsKeepMessagesOfSeveralLinesAndTheirLevel() throws {
        let backgroundURL = fileURL.appendingPathExtension("background")
        defer { try? FileManager.default.removeItem(at: backgroundURL) }
        try Data("""
            2026-12-01 10:00:00.000 [E] [API] failed
            <html>
            2026-12-01 10:00:02.000 [I] [App] info
            more info
            2026-12-01 10:00:03.000 [W] [App] last

            """.utf8).write(to: fileURL)
        try Data("2026-12-01 10:00:01.000 [E] [BackgroundUpload] first\nsecond\nthird\n".utf8).write(to: backgroundURL)
        let service = LogService(logFileURL: fileURL, backgroundLogFileURL: backgroundURL)

        var cursor = LogCursor()
        XCTAssertEqual(
            service.mergedLogEntries(after: &cursor, level: .warning).map(\.message),
            ["failed\n<html>", "first\nsecond\nthird", "last"]
        )
        cursor = LogCursor()
        XCTAssertEqual(service.mergedLogEntries(after: &cursor, limit: 2).map(\.message), ["info\nmore info", "last"])

        service.clearLogs()
        XCTAssertFalse(service.getAllMergedLogEntries().contains { $0.level >= .warning })
    }

    func testServerErrorsKeepEveryLineWhenReadFromTheFile() {
        let service = LogService(logFileURL: fileURL, backgroundLogFileURL: nil)
        let separator = "one\u{2028}two\rthree"
        service.log("HTTP 502 - <html>\r\n\r\n<body>\r\n", level: .error, category: .api)
        service.log("first\n\nthird", level: .error, category: .api)
        service.log(separator, level: .error, category: .api)

        XCTAssertEqual(
            service.getAllMergedLogEntries().map(\.message),
            ["HTTP 502 - <html>\n\n<body>\n", "first\n\nthird", separator]
        )
    }
}
