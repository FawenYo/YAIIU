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
        let timeline = LibraryTimeline(
            localDates: local.map { Date(timeIntervalSince1970: $0) }, serverAssets: assets
        )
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
        let timeline = LibraryTimeline(localDates: [Date()], serverAssets: [serverAsset(at: 1)])
        XCTAssertNil(timeline.position(of: .server(serverAsset(at: 1))))
    }

    func testOrderChangeMatchesTheNewLibrary() {
        func identifier(_ number: Int) -> String { String(format: "00000000-0000-0000-0000-%012d/L0/001", number) }
        // The second identifier has no compact form, so its position is stored separately.
        let before = [identifier(5), "legacy", identifier(3), identifier(2)]
        let after = [identifier(6), "legacy", "new-legacy", identifier(2), identifier(1)]
        func dates(_ identifiers: [String]) -> [Date] {
            identifiers.map { Date(timeIntervalSince1970: TimeInterval($0.hashValue)) }
        }
        let change = PhotoOrderChange(
            removed: [0, 2],
            inserted: Dictionary(uniqueKeysWithValues: [0, 2, 4].map { position in
                (position, (identifier: after[position], creationDate: dates(after)[position]))
            })
        )

        let (identifiers, creationDates) = change.applied(to: PhotoIdentifierList(before), dates(before))

        XCTAssertEqual(Array(identifiers), after)
        XCTAssertEqual(creationDates, dates(after))
        XCTAssertEqual(identifiers.firstIndex(of: "legacy"), 1)
    }

    func testStableDigestIsTheSameInEveryLaunch() {
        // Published FNV-1a test vectors.
        XCTAssertEqual(StableDigest.of(""), 0xcbf2_9ce4_8422_2325)
        XCTAssertEqual(StableDigest.of("foobar"), 0x85944171f73967e8)
    }
}
