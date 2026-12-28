import Foundation
import Photos
import CommonCrypto

enum PhotoSyncStatus: String {
    case pending = "pending"
    case processing = "processing"
    case notUploaded = "not_uploaded"
    case uploaded = "uploaded"
    case checking = "checking"
    case error = "error"
}

/// Result containing hashes for all resources of an asset (JPEG and RAW if present)
struct MultiResourceHashResult {
    let localIdentifier: String
    let primaryHash: String
    let primaryFileSize: Int64
    let rawHash: String?
    let rawFileSize: Int64?
    let hasRAW: Bool
    let calculatedAt: Date
}

class StreamingSHA1 {
    private var context = CC_SHA1_CTX()
    private(set) var totalSize: Int = 0

    init() {
        CC_SHA1_Init(&context)
    }

    func update(data: Data) {
        totalSize += data.count
        data.withUnsafeBytes { buffer in
            _ = CC_SHA1_Update(&context, buffer.baseAddress, CC_LONG(data.count))
        }
    }

    func finalize() -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        CC_SHA1_Final(&digest, &context)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Sendable descriptor of an asset's hashing plan: which logical resources to
/// hash and which PhotoKit version they were selected from. Selection happens
/// once in `AssetResourceSelector.select(for:)`.
struct AssetResourcePlan: Sendable {
    let localIdentifier: String
    /// RAW-only libraries hash the RAW as the primary, with no separate RAW slot.
    let isRAWOnly: Bool
    let modificationDate: Date?
    let adjustmentVersion: String
}

/// Resources selected for an asset: the primary (JPEG/video) and optional RAW.
/// `PHAssetResource` is not Sendable, so this stays with the task that
/// selected it; only `plan` may cross task boundaries.
struct AssetResources {
    let plan: AssetResourcePlan
    /// For RAW-only assets the RAW itself is the primary.
    let primaryResource: PHAssetResource
    let rawResource: PHAssetResource?
}

enum AssetResourceSelector {
    static func select(for asset: PHAsset) -> AssetResources? {
        select(for: asset, resources: PHAssetResource.assetResources(for: asset))
    }

    static func select(for asset: PHAsset, resources: [PHAssetResource]) -> AssetResources? {
        var primaryResource: PHAssetResource?
        var rawResource: PHAssetResource?

        for resource in resources {
            let isRAW = HashService.isRAWResource(resource)

            if isRAW {
                if rawResource == nil || resource.type == .alternatePhoto {
                    rawResource = resource
                }
            } else {
                let resourceType = resource.type
                if resourceType == .fullSizePhoto || resourceType == .fullSizeVideo {
                    primaryResource = resource
                } else if resourceType == .photo || resourceType == .video {
                    if primaryResource == nil {
                        primaryResource = resource
                    }
                }
            }
        }

        let isRAWOnly = primaryResource == nil
            && resources.first(where: { !HashService.isRAWResource($0) }) == nil
            && rawResource != nil

        if isRAWOnly, let raw = rawResource {
            let plan = AssetResourcePlan(
                localIdentifier: asset.localIdentifier,
                isRAWOnly: true,
                modificationDate: asset.modificationDate,
                adjustmentVersion: PhotoAssetAdjustmentVersion.make(for: asset)
            )
            return AssetResources(plan: plan, primaryResource: raw, rawResource: nil)
        }

        guard let primary = primaryResource ?? resources.first(where: { !HashService.isRAWResource($0) }) else {
            return nil
        }

        let plan = AssetResourcePlan(
            localIdentifier: asset.localIdentifier,
            isRAWOnly: false,
            modificationDate: asset.modificationDate,
            adjustmentVersion: PhotoAssetAdjustmentVersion.make(for: asset)
        )
        return AssetResources(plan: plan, primaryResource: primary, rawResource: rawResource)
    }
}

/// Reuses server checksums for a local asset that has no cached hash, such
/// as after a reinstall. Sound because the server asset carries the exact
/// PhotoKit adjustment version its bytes were read at: the same iCloud asset
/// at the same version has the same bytes, so hashing would yield this value.
enum ICloudChecksumReuse {
    struct Hashes: Equatable {
        let primary: String
        let raw: String?
    }

    enum LocalResources {
        case single
        case pair(rawFilename: String)
    }

    enum Match: Equatable {
        case reused(Hashes)
        /// The primary is proven, but no RAW states this iCloud ID; resolve it
        /// with `rawCompanion` from the primary's capture time.
        case needsRAWCompanion(primary: String, fileCreatedAt: String, rawFilename: String)
    }

    /// `localResources` lists PhotoKit resources, the expensive step, so it
    /// runs only after the server holds a candidate at this exact version;
    /// nil means the asset has no plannable resources.
    static func match(
        iCloudId: String,
        adjustmentVersion: String,
        isVideo: Bool,
        candidates: [VersionedServerChecksum],
        localResources: () -> LocalResources?
    ) -> Match? {
        // A Live Photo's paired video shares the still's iCloud ID.
        let expectedType = isVideo ? "VIDEO" : "IMAGE"
        let versioned = candidates.filter { $0.adjustmentVersion == adjustmentVersion && $0.assetType == expectedType }
        guard !versioned.isEmpty, let resources = localResources() else { return nil }

        guard case let .pair(rawFilename) = resources else {
            return uniqueChecksum(in: versioned, iCloudId: iCloudId).map { .reused(Hashes(primary: $0, raw: nil)) }
        }
        // The hash cache needs both halves of a JPEG+RAW pair. Both are IMAGE
        // assets of one iCloud asset, so only the RAW's filename tells them
        // apart. The primary's name is not compared: an edit's render has been
        // uploaded as IMG_0001.JPG, IMG_0001.jpeg and FullSizeRender.jpeg.
        let rawExtension = (rawFilename as NSString).pathExtension
        let primaries = versioned.filter {
            (($0.originalFilename ?? "") as NSString).pathExtension
                .caseInsensitiveCompare(rawExtension) != .orderedSame
        }
        guard let primary = uniqueChecksum(in: primaries, iCloudId: iCloudId) else { return nil }
        if let raw = uniqueChecksum(in: versioned.filter({ named($0, rawFilename) }), iCloudId: iCloudId) {
            return .reused(Hashes(primary: primary, raw: raw))
        }
        let captureTimes = Set(primaries.lazy.filter { $0.checksum == primary }.map(\.fileCreatedAt))
        guard captureTimes.count == 1, let fileCreatedAt = captureTimes.first ?? nil else { return nil }
        return .needsRAWCompanion(primary: primary, fileCreatedAt: fileCreatedAt, rawFilename: rawFilename)
    }

    /// Older uploads stored a pair's RAW without mobile-app metadata. The
    /// camera writes both files with one capture time, so the RAW's name at
    /// the primary's exact fileCreatedAt identifies it; a RAW stating another
    /// iCloud ID belongs to a different asset.
    static func rawCompanion(
        filename: String,
        fileCreatedAt: String,
        iCloudId: String,
        candidates: [VersionedServerChecksum]
    ) -> String? {
        let checksums = Set(candidates.lazy
            .filter {
                $0.assetType == "IMAGE" && $0.fileCreatedAt == fileCreatedAt
                    && ($0.iCloudId == nil || $0.iCloudId.flatMap(cloudGuid(of:)) == cloudGuid(of: iCloudId))
                    && named($0, filename)
            }
            .map(\.checksum))
        return checksums.count == 1 ? checksums.first : nil
    }

    /// The iCloud ID a metadata update should state. Every device sees the same
    /// iCloud asset under its own prefix, so an ID already naming the asset is
    /// kept: devices sharing a library would otherwise keep replacing it.
    static func publishedICloudId(local: String, server: String?) -> String {
        guard let server, cloudGuid(of: server) == cloudGuid(of: local) else { return local }
        return server
    }

    /// PHCloudIdentifier strings are "<library-local UUID>:<n>:<iCloud GUID>".
    /// The prefix differs per device and changes when the local library is
    /// rebuilt or restored; the GUID names the iCloud asset itself. nil when
    /// there is no GUID.
    static func cloudGuid(of iCloudId: String) -> String? {
        let guid = iCloudId.lastIndex(of: ":").map { iCloudId[iCloudId.index(after: $0)...] } ?? iCloudId[...]
        return guid.isEmpty ? nil : String(guid)
    }

    private static func named(_ candidate: VersionedServerChecksum, _ filename: String) -> Bool {
        candidate.originalFilename?.caseInsensitiveCompare(filename) == .orderedSame
    }

    /// Devices sharing a library can each have uploaded different bytes for one
    /// version; the upload stating this device's own iCloud ID then decides.
    private static func uniqueChecksum(in candidates: [VersionedServerChecksum], iCloudId: String) -> String? {
        let checksums = Set(candidates.map(\.checksum))
        guard checksums.count > 1 else { return checksums.first }
        let own = Set(candidates.lazy.filter { $0.iCloudId == iCloudId }.map(\.checksum))
        return own.count == 1 ? own.first : nil
    }
}

class HashService {
    static let shared = HashService()

    private static let rawIdentifiers: Set<String> = [
        "raw-image", "dng", "arw", "cr2", "cr3", "nef", "raf", "orf", "rw2"
    ]

    static func isRAWResource(_ resource: PHAssetResource) -> Bool {
        if resource.type == .alternatePhoto {
            return true
        }

        let uti = resource.uniformTypeIdentifier.lowercased()
        return rawIdentifiers.contains { uti.contains($0) }
    }

    private init() {}

    /// Hashes planned resources directly from `requestData` chunks, without
    /// writing temp files.
    func streamHash(_ resources: AssetResources) async throws -> MultiResourceHashResult {
        let plan = resources.plan
        let primary = try await ResourceStreamHasher.sha1Hex(of: resources.primaryResource)

        var raw: (hash: String, size: Int)?
        if !plan.isRAWOnly, let rawResource = resources.rawResource {
            raw = try await ResourceStreamHasher.sha1Hex(of: rawResource)
        }

        return MultiResourceHashResult(
            localIdentifier: plan.localIdentifier,
            primaryHash: primary.hash,
            primaryFileSize: Int64(primary.size),
            rawHash: raw?.hash,
            rawFileSize: raw.map { Int64($0.size) },
            hasRAW: raw != nil,
            calculatedAt: Date()
        )
    }
}
