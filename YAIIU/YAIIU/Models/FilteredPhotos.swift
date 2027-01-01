import Foundation
import Photos

/// The photos of a filter. They are spread over the library, and reading one of them
/// from the library's fetch loads 200 photos, for which PhotoKit keeps about 300 KB
/// until that fetch is released. They are fetched by identifier instead, a few screens
/// at a time.
final class FilteredPhotos {
    private final class Page {
        let photos: [PHAsset?]
        init(_ photos: [PHAsset?]) { self.photos = photos }
    }

    /// The fetch that `indices` are positions in.
    let library: PHFetchResult<PHAsset>
    /// In ascending order.
    let indices: [Int]
    let identifiers: PhotoIdentifierList
    private let fetch: ([String]) -> [String: PHAsset]
    private let pages = NSCache<NSNumber, Page>()
    private static let pageSize = 200

    /// `identifiers` are those of the whole library.
    init(
        library: PHFetchResult<PHAsset>, indices: [Int], identifiers: PhotoIdentifierList,
        fetch: @escaping ([String]) -> [String: PHAsset] = FilteredPhotos.fetch
    ) {
        self.library = library
        self.indices = indices
        self.identifiers = identifiers
        self.fetch = fetch
        pages.countLimit = 5
    }

    /// The photo at a position among those of the filter.
    subscript(position: Int) -> PHAsset {
        let (number, offset) = position.quotientAndRemainder(dividingBy: Self.pageSize)
        let page = pages.object(forKey: number as NSNumber) ?? loadPage(number)
        // A photo that was deleted meanwhile is only in the fetch.
        return page.photos[offset] ?? library.object(at: indices[position])
    }

    /// The photo at a position in the library. Nil when the filter leaves it out.
    func photo(at index: Int) -> PHAsset? {
        let position = LibraryTimeline.firstIndex(in: 0..<indices.count) { indices[$0] >= index }
        guard position < indices.count, indices[position] == index else { return nil }
        return self[position]
    }

    private func loadPage(_ number: Int) -> Page {
        let start = number * Self.pageSize
        let wanted = indices[start..<min(start + Self.pageSize, indices.count)].map { identifiers[$0] }
        let found = fetch(wanted)
        let page = Page(wanted.map { found[$0] })
        pages.setObject(page, forKey: number as NSNumber)
        return page
    }

    private static func fetch(_ identifiers: [String]) -> [String: PHAsset] {
        autoreleasepool {
            var found = [String: PHAsset](minimumCapacity: identifiers.count)
            PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil).enumerateObjects { photo, _, _ in
                found[photo.localIdentifier] = photo
            }
            return found
        }
    }
}
