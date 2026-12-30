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
    /// Display position of each server asset, ascending.
    private let serverPositions: [Int]

    init(localCount: Int = 0) {
        self.localCount = localCount
        serverAssets = []
        serverPositions = []
    }

    /// Both lists are sorted newest first.
    init(localDates: [Date], serverAssets: [RemoteAsset]) {
        var positions: [Int] = []
        positions.reserveCapacity(serverAssets.count)
        var newerLocalCount = 0
        for asset in serverAssets {
            while newerLocalCount < localDates.count, localDates[newerLocalCount] >= asset.creationDate {
                newerLocalCount += 1
            }
            positions.append(newerLocalCount + positions.count)
        }
        localCount = localDates.count
        self.serverAssets = serverAssets
        serverPositions = positions
    }

    var count: Int { localCount + serverAssets.count }

    subscript(position: Int) -> Item {
        let newerServerCount = serverCount(before: position)
        if newerServerCount < serverPositions.count, serverPositions[newerServerCount] == position {
            return .server(serverAssets[newerServerCount])
        }
        return .local(position - newerServerCount)
    }

    func position(of item: Item) -> Int? {
        switch item {
        case .local(let index):
            // The server assets before it are those with at most `index` local photos before them.
            return index + firstServerIndex { serverPositions[$0] - $0 > index }
        case .server(let asset):
            return serverAssets.firstIndex { $0.id == asset.id }.map { serverPositions[$0] }
        }
    }

    /// The photos of this device displayed within `range`; they are always consecutive.
    func localRange(in range: Range<Int>) -> Range<Int> {
        let start = range.lowerBound - serverCount(before: range.lowerBound)
        return start..<max(start, range.upperBound - serverCount(before: range.upperBound))
    }

    private func serverCount(before position: Int) -> Int {
        firstServerIndex { serverPositions[$0] >= position }
    }

    /// Binary search; `isAfter` is false for a prefix of the server assets and true for the rest.
    private func firstServerIndex(where isAfter: (Int) -> Bool) -> Int {
        var low = 0
        var high = serverPositions.count
        while low < high {
            let middle = (low + high) / 2
            if isAfter(middle) { high = middle } else { low = middle + 1 }
        }
        return low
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
