import Foundation
import Photos

/// Service for syncing iCloud IDs to Immich server for already uploaded assets.
/// Uses PHPhotoLibrary.cloudIdentifierMappings to retrieve iCloud IDs.
final class CloudIdSyncService {
    static let shared = CloudIdSyncService()
    
    private let uploadRecordRepo = UploadRecordRepository()
    private let batchSize = 500
    
    private init() {}

    struct PartialFailure: LocalizedError {
        let failedBatches: Int
        let totalBatches: Int
        let updated: Int

        var errorDescription: String? {
            "\(failedBatches) of \(totalBatches) metadata batches failed (\(updated) assets updated)"
        }
    }
    
    // MARK: - Public Interface
    
    /// Synchronizes iCloud IDs for all uploaded assets to the Immich server.
    /// - Parameters:
    ///   - serverURL: The Immich server URL.
    ///   - apiKey: The API key for authentication.
    ///   - progressHandler: Optional callback for progress updates (0.0 to 1.0).
    /// - Returns: The number of assets successfully updated.
    /// - Throws: `PartialFailure` after all batches ran if any of them failed.
    @available(iOS 16, *)
    func syncCloudIds(
        serverURL: String,
        apiKey: String,
        progressHandler: ((Double, String) -> Void)? = nil
    ) async throws -> Int {
        logInfo("Starting iCloud ID sync", category: .sync)
        
        progressHandler?(0.0, "Fetching uploaded assets...")
        
        // Get all uploaded asset mappings
        let mappings = await withCheckedContinuation { continuation in
            uploadRecordRepo.getAllUploadedAssetMappingsAsync { result in
                continuation.resume(returning: result)
            }
        }
        
        guard !mappings.isEmpty else {
            logInfo("No uploaded assets found for iCloud ID sync", category: .sync)
            return 0
        }
        
        logDebug("Found \(mappings.count) uploaded assets for iCloud ID sync", category: .sync)
        progressHandler?(0.05, "Found \(mappings.count) assets")
        
        // Collect local identifiers
        let localIdentifiers = Array(Set(mappings.map(\.localIdentifier)))
        
        // Get iCloud IDs in batches to avoid memory pressure
        var allCloudIds: [String: String] = [:]
        let totalBatches = (localIdentifiers.count + batchSize - 1) / batchSize
        
        for batchIndex in 0..<totalBatches {
            let start = batchIndex * batchSize
            let end = min(start + batchSize, localIdentifiers.count)
            let batchIds = Array(localIdentifiers[start..<end])
            
            let batchProgress = 0.05 + (Double(batchIndex) / Double(totalBatches)) * 0.45
            progressHandler?(batchProgress, "Fetching iCloud IDs (\(batchIndex + 1)/\(totalBatches))...")
            
            let cloudIds = getCloudIdsForAssets(localIdentifiers: batchIds)
            allCloudIds.merge(cloudIds) { _, new in new }
        }
        
        logDebug("Retrieved \(allCloudIds.count) valid iCloud IDs", category: .sync)
        
        guard !allCloudIds.isEmpty else {
            logInfo("No valid iCloud IDs found", category: .sync)
            return 0
        }
        
        progressHandler?(0.5, "Preparing metadata updates...")
        
        // The server replaces the whole mobile-app value on PUT; carry the
        // cached source checksum so metadata-only updates never drop it.
        let immichIds = mappings.map(\.immichId)
        let sourceChecksums = DatabaseManager.shared.sourceChecksums(for: immichIds)
        let states = DatabaseManager.shared.serverMetadataStates(for: immichIds)
        // Any PUT replaces the whole value, so every update that can state a
        // proven version must carry the tuple.
        let tupleIds = Set(mappings.lazy
            .filter { PhotoAssetAdjustmentVersion.isPublishable(states[$0.immichId]?.provenAdjustmentVersion) }
            .map(\.localIdentifier))
        var assetsById: [String: PHAsset] = [:]
        if !tupleIds.isEmpty {
            PHAsset.fetchAssets(withLocalIdentifiers: Array(tupleIds), options: .includingAllBurstAssets())
                .enumerateObjects { asset, _, _ in assetsById[asset.localIdentifier] = asset }
        }
        var updateItems: [MetadataUpdateItem] = []
        for (localId, immichId) in mappings {
            guard let cloudId = allCloudIds[localId] else { continue }
            // A PUT replaces the whole value, including another app's PhotoKit
            // tuple, so assets whose server value is unknown are left alone, as
            // are those that already name this iCloud asset and state a version
            // this device cannot improve.
            guard let state = states[immichId] else { continue }
            let iCloudId = ICloudChecksumReuse.publishedICloudId(local: cloudId, server: state.iCloudId)
            let asset = assetsById[localId]
            if state.iCloudId == iCloudId,
               !(state.needsAdjustmentTimePublish && asset != nil) { continue }
            let metadata = MobileAppMetadata(
                iCloudId: iCloudId,
                sourceChecksum: sourceChecksums[immichId],
                asset: asset,
                provenVersion: state.provenAdjustmentVersion
            )
            let item = MetadataUpdateItem(
                assetId: immichId,
                key: RemoteAssetMetadataItem.mobileAppKey,
                value: metadata
            )
            updateItems.append(item)
        }
        
        guard !updateItems.isEmpty else {
            logInfo("No metadata updates to send", category: .sync)
            return 0
        }
        
        logDebug("Sending \(updateItems.count) iCloud ID updates to server", category: .sync)
        
        // Send updates in batches
        var totalUpdated = 0
        var failedBatches = 0
        let updateBatches = (updateItems.count + batchSize - 1) / batchSize
        
        for batchIndex in 0..<updateBatches {
            let start = batchIndex * batchSize
            let end = min(start + batchSize, updateItems.count)
            let batch = Array(updateItems[start..<end])
            
            let uploadProgress = 0.5 + (Double(batchIndex) / Double(updateBatches)) * 0.48
            progressHandler?(uploadProgress, "Uploading iCloud IDs (\(batchIndex + 1)/\(updateBatches))...")
            
            do {
                try await ImmichAPIService.shared.updateBulkAssetMetadata(
                    items: batch,
                    serverURL: serverURL,
                    apiKey: apiKey
                )
                totalUpdated += batch.count
            } catch {
                logError("Failed to update batch \(batchIndex + 1): \(error.localizedDescription)", category: .sync)
                failedBatches += 1
            }
        }

        progressHandler?(1.0, "Completed")
        if failedBatches > 0 {
            throw PartialFailure(failedBatches: failedBatches, totalBatches: updateBatches, updated: totalUpdated)
        }
        logInfo("iCloud ID sync completed: \(totalUpdated) assets updated", category: .sync)
        
        return totalUpdated
    }
    
    // MARK: - Private Methods
    
    /// Retrieves iCloud identifiers for the given local asset identifiers.
    @available(iOS 16, *)
    private func getCloudIdsForAssets(localIdentifiers: [String]) -> [String: String] {
        var result: [String: String] = [:]
        
        let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: localIdentifiers)
        
        for (localId, mapping) in mappings {
            switch mapping {
            case .success(let cloudIdentifier):
                let cloudId = cloudIdentifier.stringValue
                // Validate cloud ID format: should be "GUID:ID:HASH", not "GUID:ID:"
                if !cloudId.hasSuffix(":") {
                    result[localId] = cloudId
                } else {
                    logDebug("Skipping incomplete cloud ID for \(localId)", category: .sync)
                }
            case .failure(let error):
                logDebug("Failed to get cloud ID for \(localId): \(error.localizedDescription)", category: .sync)
            }
        }
        
        return result
    }
}
