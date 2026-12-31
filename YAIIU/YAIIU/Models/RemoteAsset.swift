import Foundation

/// A photo or video that is only on the Immich server. Kept small because the
/// grid holds all of them at once.
struct RemoteAsset: Identifiable, Hashable {
    let id: UUID
    let creationDate: Date
    /// Zero when the server could not measure the file.
    let width: Int32
    let height: Int32
    let durationMilliseconds: Int32
    let isVideo: Bool
    let isFavorite: Bool
    /// Changes when the server renders new thumbnails, for example after an edit.
    let imageVersion: Int64

    var duration: TimeInterval { TimeInterval(durationMilliseconds) / 1000 }

    /// Immich writes its IDs in lowercase.
    var serverId: String { id.uuidString.lowercased() }
}

/// What the info panel shows about an asset on the server.
struct RemoteAssetDetails: Decodable {
    struct Exif: Decodable {
        let make: String?
        let model: String?
        let lensModel: String?
        let fNumber: Double?
        let focalLength: Double?
        let iso: Int?
        /// Seconds, written like "1/120".
        let exposureTime: String?
        let latitude: Double?
        let longitude: Double?
        let fileSizeInByte: Int64?
    }

    let originalFileName: String
    let livePhotoVideoId: String?
    let exifInfo: Exif?
}

/// 64-bit FNV-1a. Unlike `Hasher` it gives the same value in every launch.
enum StableDigest {
    static func of(_ text: UnsafePointer<UInt8>) -> UInt64 {
        var digest: UInt64 = 0xcbf2_9ce4_8422_2325
        var next = text
        while next.pointee != 0 {
            digest = (digest ^ UInt64(next.pointee)) &* 0x100_0000_01b3
            next += 1
        }
        return digest
    }

    static func of(_ text: String) -> UInt64 {
        text.utf8CString.withUnsafeBytes { of($0.assumingMemoryBound(to: UInt8.self).baseAddress!) }
    }
}
