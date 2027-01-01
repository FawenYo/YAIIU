import Foundation
import Photos

/// Display order of the photo grid, newest first: the photos on this device, with
/// photos that are only on the server placed between them by capture date.
struct LibraryTimeline {
    enum Item {
        /// Position among the displayed photos of this device.
        case local(Int)
        case server(RemoteAsset)
    }

    let localCount: Int
    let serverAssets: [RemoteAsset]
    /// Capture date by position among the photos of this device.
    private let localDate: (Int) -> Date

    init(localCount: Int = 0) {
        self.init(localCount: localCount, serverAssets: []) { _ in .distantPast }
    }

    /// Both lists are sorted newest first. The order is worked out per lookup from
    /// a few dates, so a large library can be shown before its dates were read.
    init(localCount: Int, serverAssets: [RemoteAsset], localDate: @escaping (Int) -> Date) {
        self.localCount = localCount
        self.serverAssets = serverAssets
        self.localDate = localDate
    }

    var count: Int { localCount + serverAssets.count }

    subscript(position: Int) -> Item {
        let serverIndex = serverCount(before: position)
        let localIndex = position - serverIndex
        if serverIndex < serverAssets.count,
           localIndex == localCount || localDate(localIndex) < serverAssets[serverIndex].creationDate {
            return .server(serverAssets[serverIndex])
        }
        return .local(localIndex)
    }

    /// A photo of this device comes first when both were taken at the same time.
    func position(of item: Item) -> Int? {
        switch item {
        case .local(let index):
            guard !serverAssets.isEmpty else { return index }
            let date = localDate(index)
            return index + Self.firstIndex(in: 0..<serverAssets.count) { serverAssets[$0].creationDate <= date }
        case .server(let asset):
            guard let index = serverAssets.firstIndex(where: { $0.id == asset.id }) else { return nil }
            let date = serverAssets[index].creationDate
            return index + Self.firstIndex(in: 0..<localCount) { localDate($0) < date }
        }
    }

    /// The photos of this device displayed within `range`; they are always consecutive.
    func localRange(in range: Range<Int>) -> Range<Int> {
        let start = range.lowerBound - serverCount(before: range.lowerBound)
        return start..<max(start, range.upperBound - serverCount(before: range.upperBound))
    }

    private func serverCount(before position: Int) -> Int {
        // A server asset is among the first `position` items when the local photo
        // that would fill the last of them is older.
        Self.firstIndex(in: max(0, position - localCount)..<min(position, serverAssets.count)) {
            localDate(position - $0 - 1) >= serverAssets[$0].creationDate
        }
    }

    /// Position of the newest photo in the closest month with photos that is older,
    /// or else newer, than the month of `position`. `date` is sorted newest first.
    static func newestOfMonth(older: Bool, than position: Int, count: Int, date: (Int) -> Date) -> Int? {
        let calendar = Calendar.current
        guard let month = calendar.dateInterval(of: .month, for: date(position)) else { return nil }
        if older {
            let next = firstIndex(in: position..<count) { date($0) < month.start }
            return next < count ? next : nil
        }
        let newest = firstIndex(in: 0..<position) { date($0) < month.end }
        guard newest > 0, let newer = calendar.dateInterval(of: .month, for: date(newest - 1)) else { return nil }
        return firstIndex(in: 0..<newest) { date($0) < newer.end }
    }

    /// Binary search; `matches` is false for the start of the range and true for the rest.
    private static func firstIndex(in range: Range<Int>, where matches: (Int) -> Bool) -> Int {
        var low = range.lowerBound
        var high = range.upperBound
        while low < high {
            let middle = (low + high) / 2
            if matches(middle) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

extension LibraryTimeline {
    /// `indices` are the positions of the displayed photos in `photos`; nil displays all of them.
    init(photos: PHFetchResult<PHAsset>, indices: [Int]? = nil, serverAssets: [RemoteAsset]) {
        self.init(localCount: indices?.count ?? photos.count, serverAssets: serverAssets) {
            photos.object(at: indices?[$0] ?? $0).creationDate ?? .distantPast
        }
    }
}

/// A photo or video opened in the viewer.
enum LibraryItem: Identifiable {
    case local(PHAsset)
    case server(RemoteAsset)

    var id: String {
        switch self {
        case .local(let asset): asset.localIdentifier
        case .server(let asset): asset.serverId
        }
    }

    var localAsset: PHAsset? {
        if case .local(let asset) = self { asset } else { nil }
    }

    var isVideo: Bool {
        switch self {
        case .local(let asset): asset.mediaType == .video
        case .server(let asset): asset.isVideo
        }
    }

    var pixelWidth: Int {
        switch self {
        case .local(let asset): asset.pixelWidth
        case .server(let asset): Int(asset.width)
        }
    }

    var pixelHeight: Int {
        switch self {
        case .local(let asset): asset.pixelHeight
        case .server(let asset): Int(asset.height)
        }
    }

    var duration: TimeInterval {
        switch self {
        case .local(let asset): asset.duration
        case .server(let asset): asset.duration
        }
    }

    var creationDate: Date? {
        switch self {
        case .local(let asset): asset.creationDate
        case .server(let asset): asset.creationDate
        }
    }
}
