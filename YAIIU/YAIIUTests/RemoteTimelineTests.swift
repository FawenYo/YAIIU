import Combine
import XCTest
@testable import YAIIU

@MainActor
final class RemoteTimelineTests: XCTestCase {
    private func assets(_ count: Int, prefix: String) -> [RemoteAsset] {
        (0..<count).map {
            RemoteAsset(
                id: "\(prefix)-\($0)", isImage: true, isFavorite: false, ratio: 1, thumbhash: nil,
                durationMilliseconds: nil, fileCreatedAt: "2026-12-01T00:00:00", localOffsetHours: 0
            )
        }
    }

    private func bucket(_ month: String, _ count: Int) -> RemoteTimelineBucket {
        RemoteTimelineBucket(timeBucket: month, count: count)
    }

    // Copied from an Immich 4.0.1 response, reduced to two assets.
    func testDecodesMonthAndCaptureTimeOnPhotographersClock() throws {
        let json = """
        {"duration":[12000,null],"id":["v","p"],"visibility":["timeline","timeline"],"isFavorite":[false,true],
        "isImage":[false,true],"livePhotoVideoId":[null,null],"fileCreatedAt":["2026-12-21T03:00:00","2026-12-09T23:39:00.123"],
        "localOffsetHours":[0,5.5],"projectionType":[null,null],"ratio":[1.778,1],"thumbhash":["abc=",null]}
        """
        let assets = try JSONDecoder().decode(RemoteTimelineBucketAssets.self, from: Data(json.utf8)).assets

        XCTAssertEqual(assets.map(\.id), ["v", "p"])
        XCTAssertEqual(assets[0].durationMilliseconds, 12000)
        XCTAssertEqual(assets[1].thumbhash, nil)
        XCTAssertEqual(assets[1].localCaptureDate, ISO8601DateFormatter().date(from: "2026-12-10T05:09:00Z"))
    }

    func testRejectsColumnsOfDifferentLength() {
        let json = """
        {"duration":[null],"id":["a","b"],"isFavorite":[false,false],"isImage":[true,true],
        "fileCreatedAt":["2026-12-21T03:00:00","2026-12-21T03:00:00"],"localOffsetHours":[0,0],"ratio":[1,1],"thumbhash":[null,null]}
        """
        XCTAssertThrowsError(try JSONDecoder().decode(RemoteTimelineBucketAssets.self, from: Data(json.utf8)))
    }

    func testPagingCrossesMonthsThatShrankOrBecameEmpty() async {
        let sizes = ["c": 3, "b": 0, "a": 2]
        let timeline = RemoteTimeline(
            loadBuckets: { _ in [self.bucket("c", 5), self.bucket("b", 1), self.bucket("a", 2)] },
            loadAssets: { month, _ in self.assets(sizes[month]!, prefix: month) }
        )
        await timeline.refresh()
        for month in 0..<3 { await timeline.loadMonth(month) }

        XCTAssertEqual(timeline.position(from: [0, 2], step: 1), [2, 0])
        XCTAssertEqual(timeline.position(from: [2, 0], step: -1), [0, 2])
        XCTAssertNil(timeline.position(from: [0, 0], step: -1))
        XCTAssertNil(timeline.position(from: [2, 1], step: 1))
    }

    /// The viewer can prepare the last page of a month before the month loads.
    func testPagePreparedBeforeItsMonthShrankShowsLastAsset() async {
        let timeline = RemoteTimeline(
            loadBuckets: { _ in [self.bucket("b", 5), self.bucket("a", 1)] },
            loadAssets: { month, _ in self.assets(month == "b" ? 3 : 1, prefix: month) }
        )
        await timeline.refresh()
        await timeline.loadMonth(1)
        let viewer = RemoteViewerState(timeline: timeline, position: [1, 0])
        let page = timeline.position(from: [1, 0], step: -1)
        XCTAssertEqual(page, [0, 4])

        await timeline.loadMonth(0)
        viewer.open([0, 4])

        XCTAssertEqual(viewer.asset?.id, "b-2")
        XCTAssertEqual(timeline.position(from: [0, 4], step: -1), [0, 1])
        XCTAssertEqual(timeline.position(from: [0, 4], step: 1), [1, 0])
        var revealed: IndexPath?
        let subscription = timeline.changes.sink { if case .reveal(let position) = $0 { revealed = position } }
        defer { subscription.cancel() }
        timeline.reveal(viewer.position)
        XCTAssertEqual(revealed, [0, 2])
    }

    func testMonthLoadedBeforeRefreshNeverReplacesNewerData() async {
        let started = expectation(description: "Old request started")
        var release: CheckedContinuation<Void, Never>?
        var requests = 0
        let timeline = RemoteTimeline(
            loadBuckets: { _ in [self.bucket("a", 1)] },
            loadAssets: { @MainActor _, _ in
                requests += 1
                guard requests == 1 else { return self.assets(1, prefix: "new") }
                await withCheckedContinuation { release = $0; started.fulfill() }
                return self.assets(1, prefix: "old")
            }
        )
        await timeline.refresh()
        let oldLoad = Task { await timeline.loadMonth(0) }
        await fulfillment(of: [started], timeout: 5)

        await timeline.refresh()
        await timeline.loadMonth(0)
        release?.resume()
        await oldLoad.value

        XCTAssertEqual(timeline.asset(at: [0, 0])?.id, "new-0")
    }

    func testReopeningKeepsLoadedMonthsUnlessTheyChanged() async {
        var buckets = [bucket("b", 1), bucket("a", 1)]
        let timeline = RemoteTimeline(
            loadBuckets: { _ in buckets },
            loadAssets: { month, _ in self.assets(1, prefix: month) }
        )
        await timeline.refresh()
        await timeline.loadMonth(0)
        await timeline.loadMonth(1)
        var reloads = 0
        let subscription = timeline.changes.sink { _ in reloads += 1 }
        defer { subscription.cancel() }

        await timeline.refresh(keepingUnchangedMonths: true)
        XCTAssertEqual(reloads, 0)

        buckets = [bucket("b", 2), bucket("a", 1)]
        await timeline.refresh(keepingUnchangedMonths: true)
        XCTAssertEqual(reloads, 1)
        XCTAssertFalse(timeline.isLoaded(month: 0))
        XCTAssertTrue(timeline.isLoaded(month: 1))
    }

    func testFailureKeepsLibraryOnScreenAndMonthCanBeRetried() async {
        var isOffline = false
        let timeline = RemoteTimeline(
            loadBuckets: { _ in
                if isOffline { throw URLError(.notConnectedToInternet) }
                return [self.bucket("a", 1)]
            },
            loadAssets: { month, _ in
                if isOffline { throw URLError(.notConnectedToInternet) }
                return self.assets(1, prefix: month)
            }
        )
        await timeline.refresh()
        isOffline = true
        await timeline.refresh()
        await timeline.loadMonth(0)
        XCTAssertEqual(timeline.phase, .loaded)
        XCTAssertNotNil(timeline.refreshError)

        isOffline = false
        await timeline.loadMonth(0)
        XCTAssertEqual(timeline.asset(at: [0, 0])?.id, "a-0")
        // New photos are still missing until the list itself is refreshed.
        XCTAssertNotNil(timeline.refreshError)
        await timeline.refresh()
        XCTAssertNil(timeline.refreshError)
    }

    func testLoadedMonthDoesNotHideThatAnotherIsMissing() async {
        var isBroken = true
        let timeline = RemoteTimeline(
            loadBuckets: { _ in [self.bucket("b", 1), self.bucket("a", 1)] },
            loadAssets: { month, _ in
                if month == "b", isBroken { throw URLError(.timedOut) }
                return self.assets(1, prefix: month)
            }
        )
        await timeline.refresh()
        await timeline.loadMonth(0)
        await timeline.loadMonth(1)
        XCTAssertNotNil(timeline.refreshError)

        // Reopening the tab must make the grid ask for the missing month again.
        var reloads = 0
        let subscription = timeline.changes.sink { if case .reload = $0 { reloads += 1 } }
        defer { subscription.cancel() }
        await timeline.refresh(keepingUnchangedMonths: true)
        XCTAssertEqual(reloads, 1)
        XCTAssertTrue(timeline.isLoaded(month: 1))

        await timeline.loadMonth(0)
        XCTAssertNotNil(timeline.refreshError)
        isBroken = false
        await timeline.loadMonth(0)
        XCTAssertNil(timeline.refreshError)
    }
}
