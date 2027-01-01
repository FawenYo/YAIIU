import Photos
import XCTest
@testable import YAIIU

final class FilteredPhotosTests: XCTestCase {
    private let identifiers = (0..<2_000).map { _ in "\(UUID().uuidString)/L0/001" }
    /// Every third photo of the library, on three pages.
    private let indices = Array(stride(from: 1, to: 1_350, by: 3))
    private var fetched: [[String]] = []
    private var photos: [String: PHAsset] = [:]

    private func makeFilteredPhotos() -> FilteredPhotos {
        FilteredPhotos(
            library: PHFetchResult(), indices: indices, identifiers: PhotoIdentifierList(identifiers)
        ) { [unowned self] wanted in
            fetched.append(wanted)
            let found = Dictionary(uniqueKeysWithValues: wanted.map { ($0, PHAsset()) })
            photos.merge(found) { _, new in new }
            return found
        }
    }

    func testReadsEveryPhotoWithFewFetches() {
        let filtered = makeFilteredPhotos()
        for (position, index) in indices.enumerated() {
            XCTAssertIdentical(filtered[position], photos[identifiers[index]])
        }
        XCTAssertEqual(fetched.flatMap { $0 }, indices.map { identifiers[$0] })
        XCTAssertEqual(fetched.count, 3)
    }

    func testFindsPhotosByTheirPositionInTheLibrary() {
        let filtered = makeFilteredPhotos()
        for (position, index) in indices.enumerated() {
            XCTAssertIdentical(filtered.photo(at: index), filtered[position])
        }
        for index in [0, 2, 1_349, 1_999] { XCTAssertNil(filtered.photo(at: index)) }
    }
}
