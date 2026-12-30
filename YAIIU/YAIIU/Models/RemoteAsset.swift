import Foundation

/// One month of the server timeline. The server reports the size of every month
/// up front and returns a month's assets separately.
struct RemoteTimelineBucket: Decodable, Equatable {
    /// Sent back to the server unchanged to request the month's assets.
    let timeBucket: String
    let count: Int

    /// First day of the month as midnight UTC.
    var month: Date? { RemoteAsset.utcDate(from: String(timeBucket.prefix(10)) + "T00:00:00") }
}

/// An asset on the Immich server, as listed in its timeline.
struct RemoteAsset: Identifiable, Equatable {
    let id: String
    let isImage: Bool
    let isFavorite: Bool
    /// Width divided by height.
    let ratio: Double
    /// Changes when the server renders new thumbnails, for example after an edit.
    let thumbhash: String?
    let durationMilliseconds: Int?
    /// Parsed on demand; a month can hold thousands of assets.
    let fileCreatedAt: String
    let localOffsetHours: Double

    /// Capture time on the photographer's clock. Format it in UTC.
    var localCaptureDate: Date? {
        Self.utcDate(from: fileCreatedAt)?.addingTimeInterval(localOffsetHours * 3600)
    }

    /// The server sends UTC with or without fractional seconds and a zone suffix.
    static func utcDate(from string: String) -> Date? {
        try? Date.ISO8601FormatStyle().parse(string.prefix(19) + "Z")
    }
}

/// The server sends a month as parallel arrays, one per property.
struct RemoteTimelineBucketAssets: Decodable {
    let assets: [RemoteAsset]

    private enum CodingKeys: String, CodingKey {
        case id, isImage, isFavorite, ratio, thumbhash, duration, fileCreatedAt, localOffsetHours
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let ids = try container.decode([String].self, forKey: .id)

        func column<Value: Decodable>(_ key: CodingKeys) throws -> [Value] {
            let values = try container.decode([Value].self, forKey: key)
            guard values.count == ids.count else {
                throw DecodingError.dataCorruptedError(
                    forKey: key, in: container, debugDescription: "Expected \(ids.count) values, got \(values.count)"
                )
            }
            return values
        }

        let isImage: [Bool] = try column(.isImage)
        let isFavorite: [Bool] = try column(.isFavorite)
        let ratio: [Double] = try column(.ratio)
        let thumbhash: [String?] = try column(.thumbhash)
        let duration: [Int?] = try column(.duration)
        let fileCreatedAt: [String] = try column(.fileCreatedAt)
        let localOffsetHours: [Double] = try column(.localOffsetHours)

        assets = ids.indices.map { index in
            RemoteAsset(
                id: ids[index],
                isImage: isImage[index],
                isFavorite: isFavorite[index],
                ratio: ratio[index],
                thumbhash: thumbhash[index],
                durationMilliseconds: duration[index],
                fileCreatedAt: fileCreatedAt[index],
                localOffsetHours: localOffsetHours[index]
            )
        }
    }
}
