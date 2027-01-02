import Foundation

struct UploadRecord {
    let id: Int
    let localIdentifier: String
    let resourceType: String
    let filename: String
    let immichId: String?
    let uploadedAt: String?
    let fileSize: Int64
    let isDuplicate: Bool
}

struct HashCacheRecord {
    let id: Int
    let localIdentifier: String
    let sha1Hash: String
    let fileSize: Int64
    let syncStatus: String
    let isOnServer: Bool
    let calculatedAt: String?
    let checkedAt: String?
}

struct ServerAssetRecord {
    let immichId: String
    let checksum: String
    let sourceChecksum: String?
    let originalFilename: String?
    let assetType: String?
    let updatedAt: String?
    let iCloudId: String?
    let ownerId: String?
    var livePhotoVideoId: String?
    var display: ServerAssetDisplay?

    init(immichId: String, checksum: String, sourceChecksum: String? = nil, originalFilename: String? = nil, assetType: String? = nil, updatedAt: String? = nil, iCloudId: String? = nil, ownerId: String? = nil) {
        self.immichId = immichId
        self.checksum = checksum
        self.sourceChecksum = sourceChecksum
        self.originalFilename = originalFilename
        self.assetType = assetType
        self.updatedAt = updatedAt
        self.iCloudId = iCloudId
        self.ownerId = ownerId
    }
}

/// What the photo grid needs to show an asset that is only on the server.
struct ServerAssetDisplay: Equatable {
    /// "timeline", "archive", "hidden" (a Live Photo's video) or "locked".
    var visibility: String?
    var isFavorite = false
    var width: Int?
    var height: Int?
    var durationMilliseconds: Int?
    /// Changes when the server renders new thumbnails, for example after an edit.
    var imageVersion: Int64?
}

struct VersionedServerChecksum: Equatable {
    let iCloudId: String?
    /// nil when the server asset predates adjustment-version metadata.
    let adjustmentVersion: String?
    let assetType: String?
    let originalFilename: String?
    let fileCreatedAt: String?
    /// Checksum of the bytes read from PhotoKit: source_checksum when the
    /// upload was rewritten, otherwise the server checksum.
    let checksum: String
}

struct ServerMetadataState: Equatable {
    let iCloudId: String?
    /// Version stated by the server's PhotoKit tuple.
    let adjustmentVersion: String?
    /// Version of a local hash equal to the server bytes.
    let provenAdjustmentVersion: String?

    var needsAdjustmentTimePublish: Bool {
        PhotoAssetAdjustmentVersion.needsPublish(proven: provenAdjustmentVersion, published: adjustmentVersion)
    }
}

struct SyncMetadata {
    let lastSyncTime: Date?
    let lastSyncType: String?
    let userId: String?
    let serverURL: String?
    let totalAssets: Int
    let lastAck: String?
    /// False while the cache holds assets from before schema version 21: they
    /// lack display columns, and before version 20 a missing
    /// `live_photo_video_id` does not mean that there is no video.
    var hasLivePhotoVideos = true
    var detailsReceive: AssetDetailsReceive?
}

/// Receiving every asset again to fill in what an update added to the cache. It
/// can take minutes and continue on a later launch. The server keeps a single
/// checkpoint, so the one of the regular sync has to be remembered here.
struct AssetDetailsReceive {
    var syncCheckpoint: String
    /// The last asset received; nil before the first.
    var position: String?
}

struct MultiResourceHashRecord {
    let assetId: String
    let primaryHash: String
    let rawHash: String?
    let hasRAW: Bool
    let primaryOnServer: Bool
    let rawOnServer: Bool
}

struct UploadedAssetFavoriteInfo {
    let localIdentifier: String
    let immichId: String
    let storedFavorite: Bool
}
