import XCTest
@testable import YAIIU

final class LibraryTimelineTests: XCTestCase {
    private func serverAsset(at seconds: TimeInterval) -> RemoteAsset {
        RemoteAsset(
            id: UUID(), creationDate: Date(timeIntervalSince1970: seconds), width: 1, height: 1,
            durationMilliseconds: 0, isVideo: false, isFavorite: false, imageVersion: 0
        )
    }

    /// Compares every lookup with a plain sorted list.
    private func check(local: [TimeInterval], server: [TimeInterval], line: UInt = #line) {
        let assets = server.map(serverAsset)
        let timeline = LibraryTimeline(localCount: local.count, serverAssets: assets) {
            Date(timeIntervalSince1970: local[$0])
        }
        var photos: [(date: TimeInterval, order: Int, name: String)] = []
        for (index, date) in local.enumerated() { photos.append((date, photos.count, "local-\(index)")) }
        for (index, date) in server.enumerated() { photos.append((date, photos.count, "server-\(index)")) }
        // A photo of this device comes first when both were taken at the same time.
        photos.sort { $0.date == $1.date ? $0.order < $1.order : $0.date > $1.date }
        let expected = photos.map(\.name)
        let names = (0..<timeline.count).map { position -> String in
            switch timeline[position] {
            case .local(let index): "local-\(index)"
            case .server(let asset): "server-\(assets.firstIndex(of: asset)!)"
            }
        }
        XCTAssertEqual(names, expected, line: line)
        for position in 0..<timeline.count {
            XCTAssertEqual(timeline.position(of: timeline[position]), position, line: line)
        }
        for start in 0...timeline.count {
            for end in start...timeline.count {
                let indices = names[start..<end].compactMap { name in
                    name.hasPrefix("local-") ? Int(name.dropFirst(6)) : nil
                }
                XCTAssertEqual(Array(timeline.localRange(in: start..<end)), indices, line: line)
            }
        }
    }

    func testServerPhotosAreOrderedByDateBetweenLocalPhotos() {
        check(local: [90, 50, 50, 10], server: [100, 95, 50, 20, 1])
        check(local: [], server: [3, 2, 1])
        check(local: [3, 2, 1], server: [])
        check(local: [3, 2, 1], server: [0, -1])
        check(local: [], server: [])
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20 {
            func dates() -> [TimeInterval] {
                (0..<Int.random(in: 0...12, using: &generator))
                    .map { _ in TimeInterval(Int.random(in: 0...9, using: &generator)) }.sorted(by: >)
            }
            check(local: dates(), server: dates())
        }
    }

    func testUnknownServerPhotoHasNoPosition() {
        let timeline = LibraryTimeline(localCount: 1, serverAssets: [serverAsset(at: 1)]) { _ in Date() }
        XCTAssertNil(timeline.position(of: .server(serverAsset(at: 1))))
    }

    /// Reading the dates of a large library takes seconds, which a launch must not wait for.
    func testFirstScreenReadsOnlyTheNewestDates() {
        let assets = (0..<1_000).map { serverAsset(at: -2 * TimeInterval($0)) }
        var oldestRead = 0
        let timeline = LibraryTimeline(localCount: 100_000, serverAssets: assets) { index in
            oldestRead = max(oldestRead, index)
            return Date(timeIntervalSince1970: -TimeInterval(index))
        }
        for position in 0..<30 { _ = timeline[position] }
        XCTAssertEqual(timeline.count, 101_000)
        XCTAssertLessThan(oldestRead, 30)
    }

    /// Every date read elsewhere can load a hundred photos from the photo library.
    func testLookupsNextToEachOtherReadOnlyDatesNearby() {
        let assets = (0..<20_000).map { serverAsset(at: -5 * TimeInterval($0)) }
        var read: [Int] = []
        let timeline = LibraryTimeline(localCount: 100_000, serverAssets: assets) { index in
            read.append(index)
            return Date(timeIntervalSince1970: -TimeInterval(index))
        }
        _ = timeline[60_000]
        read = []
        for position in 60_000..<60_030 {
            _ = timeline[position]
            _ = timeline.localRange(in: position - 12..<position + 13)
        }
        XCTAssertEqual(timeline.date(at: 60_000).timeIntervalSince1970, -50_000)
        XCTAssertLessThan(read.max()! - read.min()!, 100)
    }

    /// The scrubber reads the timeline from a fetch that can be ahead of the grid's or behind it.
    func testLookupsAreRightAfterOnesInAnotherOrder() {
        let server = (0..<600).map { TimeInterval(-5_700 * $0 - 60) }
        let original = (0..<2_000).map { TimeInterval(-1_800 * $0) }
        // As many photos, one of which was dated back.
        let changed = original.filter { $0 != original[300] } + [original[1_999] - 86_400]
        for (scrubber, grid) in [(original, changed), (changed, original)] {
            var local = scrubber
            let timeline = LibraryTimeline(localCount: local.count, serverAssets: server.map(serverAsset)) {
                Date(timeIntervalSince1970: local[$0])
            }
            let expected = (grid + server).sorted(by: >)
            for position in stride(from: 1, to: timeline.count, by: 7) {
                local = scrubber
                _ = timeline[position]
                local = grid
                for position in position..<min(timeline.count, position + 3) {
                    XCTAssertEqual(timeline.date(at: position).timeIntervalSince1970, expected[position])
                }
            }
        }
    }

    func testStepsToTheNewestPhotoOfTheNextMonthWithPhotos() {
        let dates = [(2026, 8, 20), (2026, 8, 2), (2026, 5, 31), (2026, 5, 1), (2025, 12, 25)].map { year, month, day in
            DateComponents(calendar: .current, year: year, month: month, day: day).date!
        }
        func steps(older: Bool) -> [Int?] {
            dates.indices.map { position in
                LibraryTimeline.newestOfMonth(older: older, than: position, count: dates.count) { dates[$0] }
            }
        }
        XCTAssertEqual(steps(older: true), [2, 2, 4, 4, nil])
        XCTAssertEqual(steps(older: false), [nil, nil, 0, 0, 2])
    }

    @MainActor
    func testScrubberReachesBothEndsBetweenTheBars() {
        let grid = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 500))
        grid.contentInset = UIEdgeInsets(top: 40, left: 0, bottom: 60, right: 0)
        grid.contentSize = CGSize(width: 100, height: 2_000)
        grid.scrollPosition = 1
        XCTAssertEqual(grid.contentOffset.y, 1_560)
        XCTAssertEqual(grid.scrollPosition, 1)
        grid.scrollPosition = 0
        XCTAssertEqual(grid.contentOffset.y, -40)

        grid.contentOffset.y = -120
        XCTAssertEqual(grid.scrollPosition, 0, "pulled down to refresh")
        grid.contentSize.height = 300
        grid.scrollPosition = 1
        XCTAssertEqual(grid.contentOffset.y, -40, "nothing to scroll")
    }

    func testStableDigestIsTheSameInEveryLaunch() {
        // Published FNV-1a test vectors.
        XCTAssertEqual(StableDigest.of(""), 0xcbf2_9ce4_8422_2325)
        XCTAssertEqual(StableDigest.of("foobar"), 0x85944171f73967e8)
    }
}
