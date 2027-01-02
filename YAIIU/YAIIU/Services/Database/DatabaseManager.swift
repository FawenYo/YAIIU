import Foundation
import Photos
import SQLite3

/// Facade for database operations.
/// Delegates to specialized repositories while maintaining backward compatibility.
final class DatabaseManager {
    static let shared = DatabaseManager()
    
    private let uploadRepo: UploadRecordRepository
    private let hashRepo: HashCacheRepository
    private let serverRepo: ServerAssetRepository
    private let favoriteRepo: FavoriteRepository
    private let connection: SQLiteConnection
    
    private init() {
        self.connection = SQLiteConnection.shared
        self.uploadRepo = UploadRecordRepository(connection: connection)
        self.hashRepo = HashCacheRepository(connection: connection)
        self.serverRepo = ServerAssetRepository(connection: connection)
        self.favoriteRepo = FavoriteRepository(connection: connection)
        logDebug("DatabaseManager initialized", category: .database)
    }
    
    // MARK: - Upload Record Management
    
    func isAssetUploaded(localIdentifier: String, resourceType: String = "primary") -> Bool {
        uploadRepo.isAssetUploaded(localIdentifier: localIdentifier, resourceType: resourceType)
    }
    
    func isAnyResourceUploaded(localIdentifier: String) -> Bool {
        uploadRepo.isAnyResourceUploaded(localIdentifier: localIdentifier)
    }
    
    func recordUploadedAsset(
        localIdentifier: String,
        resourceType: String,
        filename: String,
        immichId: String,
        fileSize: Int64 = 0,
        isDuplicate: Bool = false,
        isFavorite: Bool = false
    ) {
        uploadRepo.recordUploadedAsset(
            localIdentifier: localIdentifier,
            resourceType: resourceType,
            filename: filename,
            immichId: immichId,
            fileSize: fileSize,
            isDuplicate: isDuplicate,
            isFavorite: isFavorite
        )
    }
    
    func getUploadedCount() -> Int {
        uploadRepo.getUploadedCount()
    }
    
    func getUploadedCountAsync(completion: @escaping (Int) -> Void) {
        uploadRepo.getUploadedCountAsync(completion: completion)
    }
    
    func getUploadedResourceCount() -> Int {
        uploadRepo.getUploadedResourceCount()
    }
    
    func getUploadRecords(for localIdentifier: String) -> [UploadRecord] {
        uploadRepo.getUploadRecords(for: localIdentifier)
    }

    func unlinkedLivePhotoPairs() -> [(localIdentifier: String, stillId: String, videoId: String)] {
        uploadRepo.unlinkedLivePhotoPairs()
    }

    func recordLivePhotoLink(localIdentifier: String, stillId: String, videoId: String) {
        uploadRepo.recordLivePhotoLink(localIdentifier: localIdentifier, stillId: stillId, videoId: videoId)
    }

    func livePhotosWithoutServerVideo(among livePhotoIds: [String]) -> Set<String>? {
        uploadRepo.livePhotosWithoutServerVideo(among: livePhotoIds)
    }

    func livePhotosMarkedVideoMissing() -> Set<String> {
        uploadRepo.livePhotosMarkedVideoMissing()
    }

    func markLivePhotoVideosMissing(_ missing: Set<String>, clearing found: Set<String>) -> Bool {
        uploadRepo.markLivePhotoVideosMissing(missing, clearing: found)
    }
    
    func deleteUploadRecord(for localIdentifier: String) {
        uploadRepo.deleteUploadRecord(for: localIdentifier)
    }
    
    func clearAllUploadRecords() {
        uploadRepo.clearAllUploadRecords()
    }
    
    // MARK: - Hash Cache Management
    
    func saveHashCache(localIdentifier: String, sha1Hash: String, fileSize: Int64 = 0, syncStatus: String = "pending") {
        hashRepo.saveHashCache(localIdentifier: localIdentifier, sha1Hash: sha1Hash)
    }
    
    func saveMultiResourceHashCache(
        localIdentifier: String,
        primaryHash: String,
        rawHash: String?,
        hasRAW: Bool,
        modificationDate: Date? = nil,
        adjustmentVersion: String? = nil
    ) {
        hashRepo.saveMultiResourceHashCache(
            localIdentifier: localIdentifier,
            primaryHash: primaryHash,
            rawHash: rawHash,
            hasRAW: hasRAW,
            modificationDate: modificationDate,
            adjustmentVersion: adjustmentVersion
        )
    }
    
    func saveServerVerifiedHashes(_ entries: [HashCacheRepository.MultiResourceHashEntry]) {
        hashRepo.saveServerVerifiedHashes(entries)
    }

    func hasUncheckedHashes() -> Bool {
        hashRepo.hasUncheckedHashes()
    }

    @discardableResult
    func batchSaveHashCache(items: [(localIdentifier: String, sha1Hash: String, fileSize: Int64, syncStatus: String, adjustmentVersion: String?)]) -> Bool {
        hashRepo.batchSaveHashCache(items: items)
    }
    
    func storedAdjustmentVersions(for identifiers: [String]) -> [String: String] {
        hashRepo.storedAdjustmentVersions(for: identifiers)
    }

    func unversionedHashCacheRows() -> [(localIdentifier: String, sha1Hash: String)] {
        hashRepo.unversionedHashCacheRows()
    }

    func hashCacheRowsNeedingPhotoKitBaseline() -> [(localIdentifier: String, sha1Hash: String)] {
        hashRepo.hashCacheRowsNeedingPhotoKitBaseline()
    }

    func countHashCacheRowsNeedingPhotoKitBaseline() -> Int {
        hashRepo.countHashCacheRowsNeedingPhotoKitBaseline()
    }

    func hashCacheRowsNeedingPhotoKitBaseline(
        after identifier: String?,
        limit: Int
    ) -> [(localIdentifier: String, sha1Hash: String)] {
        hashRepo.hashCacheRowsNeedingPhotoKitBaseline(after: identifier, limit: limit)
    }

    @discardableResult
    func backfillPhotoKitVersionMetadata(
        _ updates: [(
            localIdentifier: String,
            sha1Hash: String,
            modificationDate: Date?,
            adjustmentVersion: String
        )]
    ) -> (filled: Int, invalidated: Int) {
        hashRepo.backfillPhotoKitVersionMetadata(updates)
    }

    @discardableResult
    func backfillUnversionedHashDates(
        _ updates: [(localIdentifier: String, sha1Hash: String, modificationDate: Date)]
    ) -> Int {
        hashRepo.backfillUnversionedHashDates(updates)
    }

    func getHashCache(localIdentifier: String) -> HashCacheRecord? {
        hashRepo.getHashCache(localIdentifier: localIdentifier)
    }

    func cachedHashIdentifiers(for identifiers: [String]) -> Set<String>? {
        hashRepo.cachedHashIdentifiers(for: identifiers)
    }
    
    func updateHashCacheServerStatus(localIdentifier: String, isOnServer: Bool, syncStatus: String = "checked") {
        hashRepo.updateHashCacheServerStatus(localIdentifier: localIdentifier, isOnServer: isOnServer)
    }
    
    func updateMultiResourceHashCacheServerStatus(
        localIdentifier: String,
        primaryOnServer: Bool,
        rawOnServer: Bool
    ) {
        hashRepo.updateMultiResourceHashCacheServerStatus(
            localIdentifier: localIdentifier,
            primaryOnServer: primaryOnServer,
            rawOnServer: rawOnServer
        )
    }
    
    func verifyHashCacheBatch(
        identifiers: [String],
        ownerId: String?
    ) -> [CloudMetadataCandidate]? {
        hashRepo.verifyHashCacheBatch(identifiers: identifiers, ownerId: ownerId)
    }

    func batchUpdateHashCacheServerStatus(results: [(String, Bool)]) {
        hashRepo.batchUpdateHashCacheServerStatus(results: results)
    }
    
    func getAssetsOnServerAsync(completion: @escaping (Set<String>) -> Void) {
        hashRepo.getAssetsOnServerAsync(completion: completion)
    }
    
    func isLocalPhotoInventoryReady() -> Bool {
        hashRepo.isLocalPhotoInventoryReady()
    }

    func beginLocalPhotoInventoryBootstrap() -> Bool {
        hashRepo.beginLocalPhotoInventoryBootstrap()
    }

    func appendLocalPhotoInventoryBatch(
        _ entries: [(identifier: String, isHidden: Bool, isBurstFrame: Bool)]
    ) -> Bool {
        hashRepo.appendLocalPhotoInventoryBatch(entries)
    }

    func finishLocalPhotoInventoryBootstrap() -> Bool {
        hashRepo.finishLocalPhotoInventoryBootstrap()
    }

    func commitInitialForegroundPhotoBootstrap(tokenData: Data) -> Bool {
        hashRepo.commitInitialForegroundPhotoBootstrap(tokenData: tokenData)
    }

    @discardableResult
    func invalidateLocalPhotoInventory() -> Bool {
        hashRepo.invalidateLocalPhotoInventory()
    }

    func countNotUploadedVisibleAssets() -> Int? {
        hashRepo.countNotUploadedVisibleAssets()
    }

    func notUploadedVisibleAssets() -> [String]? {
        hashRepo.notUploadedVisibleAssets()
    }

    func getAllSyncStatusAsync(completion: @escaping (PhotoStatusTable) -> Void) {
        connection.dbQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(PhotoStatusTable()) }
                return
            }
            
            // Build uploaded resource types map
            var uploadedResourceTypes: [String: Set<String>] = [:]
            let uploadedDetailSql = "SELECT asset_id, resource_type FROM uploaded_assets;"
            var statement: OpaquePointer?
            
            if sqlite3_prepare_v2(self.connection.db, uploadedDetailSql, -1, &statement, nil) == SQLITE_OK {
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let assetIdCString = sqlite3_column_text(statement, 0),
                       let resourceTypeCString = sqlite3_column_text(statement, 1) {
                        let assetId = String(cString: assetIdCString)
                        let resourceType = String(cString: resourceTypeCString)
                        if uploadedResourceTypes[assetId] == nil {
                            uploadedResourceTypes[assetId] = []
                        }
                        uploadedResourceTypes[assetId]?.insert(resourceType)
                    }
                }
            }
            sqlite3_finalize(statement)
            
            let hasServerCache = self.serverRepo.hasServerCacheInternal()
            
            self.hashRepo.getAllSyncStatusAsync(
                uploadedResourceTypes: uploadedResourceTypes,
                hasServerCache: hasServerCache,
                completion: completion
            )
        }
    }
    
    func getAssetsNeedingHashAsync(allIdentifiers: [String], completion: @escaping ([String]) -> Void) {
        hashRepo.getAssetsNeedingHashAsync(allIdentifiers: allIdentifiers, completion: completion)
    }
    
    func getHashesNeedingCheckAsync(completion: @escaping ([(String, String)]) -> Void) {
        hashRepo.getHashesNeedingCheckAsync(completion: completion)
    }
    
    func getHashesNotOnServerAsync(completion: @escaping ([(String, String)]) -> Void) {
        hashRepo.getHashesNotOnServerAsync(completion: completion)
    }
    
    @discardableResult
    func invalidateHashChecksForServerChanges(checksums: [String], fullReset: Bool) -> Bool {
        hashRepo.invalidateHashChecksForServerChanges(checksums: checksums, fullReset: fullReset)
    }

    @discardableResult
    func invalidateHashChecksForLocalIdentifiers(_ identifiers: [String]) -> Bool {
        hashRepo.invalidateHashChecksForLocalIdentifiers(identifiers)
    }

    func getMultiResourceHashesNotFullyOnServerAsync(completion: @escaping ([MultiResourceHashRecord]) -> Void) {
        hashRepo.getMultiResourceHashesNotFullyOnServerAsync(completion: completion)
    }
    
    func getHashCacheStatsAsync(completion: @escaping (Int, Int, Int) -> Void) {
        hashRepo.getHashCacheStatsAsync(completion: completion)
    }
    
    func deleteHashCacheRecord(localIdentifier: String) {
        hashRepo.deleteHashCacheRecord(localIdentifier: localIdentifier)
    }
    
    func batchDeleteHashCacheRecords(localIdentifiers: [String]) {
        hashRepo.batchDeleteHashCacheRecords(localIdentifiers: localIdentifiers)
    }

    // MARK: - Foreground PhotoKit persistent-change journal

    func loadForegroundPhotoToken() -> Data? {
        hashRepo.loadForegroundPhotoToken()
    }

    @discardableResult
    func applyForegroundPhotoChanges(
        snapshots: [PhotoAssetSnapshot],
        pendingIdentifiers: Set<String>,
        deletedIdentifiers: Set<String>,
        tokenData: Data,
        bootstrap: Bool
    ) -> Bool {
        hashRepo.applyForegroundPhotoChanges(
            snapshots: snapshots,
            pendingIdentifiers: pendingIdentifiers,
            deletedIdentifiers: deletedIdentifiers,
            tokenData: tokenData,
            bootstrap: bootstrap
        )
    }

    func commitForegroundPhotoJournalWindow(
        range: PhotoChangeJournalRange,
        snapshots: [PhotoAssetSnapshot],
        expectedTokenData: Data,
        tokenData: Data
    ) -> ForegroundPhotoCommitResult {
        hashRepo.commitForegroundPhotoJournalWindow(
            range: range,
            snapshots: snapshots,
            expectedTokenData: expectedTokenData,
            tokenData: tokenData
        )
    }

    func realignForegroundPhotoChanges(
        snapshots: [PhotoAssetSnapshot],
        pendingIdentifiers: Set<String>,
        backgroundTokenData: Data
    ) -> ForegroundPhotoCommitResult {
        hashRepo.realignForegroundPhotoChanges(
            snapshots: snapshots,
            pendingIdentifiers: pendingIdentifiers,
            backgroundTokenData: backgroundTokenData
        )
    }

    func loadBackgroundPhotoToken() -> Data? {
        hashRepo.loadBackgroundPhotoToken()
    }

    func classifyForegroundPendingIdentifiers() -> (
        visibleWithoutEvidence: [String],
        hidden: Set<String>,
        needsPhotoKit: [String]
    )? {
        hashRepo.classifyForegroundPendingIdentifiers()
    }

    func getPendingForegroundPhotoIdentifiers() -> [String] {
        hashRepo.getPendingForegroundPhotoIdentifiers()
    }

    @discardableResult
    func reconcileForegroundPendingAssets(snapshots: [PhotoAssetSnapshot]) -> Set<String> {
        hashRepo.reconcileForegroundPendingAssets(snapshots: snapshots)
    }

    @discardableResult
    func discardForegroundPendingIdentifiers(_ identifiers: Set<String>) -> Bool {
        hashRepo.discardForegroundPendingIdentifiers(identifiers)
    }

    func resetCacheForModifiedAssets(snapshots: [PhotoAssetSnapshot], pruneOrphans: Bool = false) {
        hashRepo.resetCacheForModifiedAssets(snapshots: snapshots, pruneOrphans: pruneOrphans)
    }
    
    // MARK: - Server Assets Cache Management
    
    @discardableResult
    func saveServerAssets(_ assets: [ServerAssetRecord], syncType: String = "full") -> Bool {
        serverRepo.saveServerAssets(assets, syncType: syncType)
    }

    @discardableResult
    func applyMetadataChanges(_ changes: AssetMetadataChanges) -> Bool {
        serverRepo.applyMetadataChanges(changes)
    }

    func serverMetadataStates(for immichIds: [String]) -> [String: ServerMetadataState] {
        serverRepo.metadataStates(for: immichIds)
    }
    
    @discardableResult
    func deleteServerAssets(_ immichIds: [String], retainingMetadata: Bool) -> Bool {
        serverRepo.deleteServerAssets(immichIds, retainingMetadata: retainingMetadata)
    }

    func pendingSourceChecksums(for immichIds: [String]) -> [String] {
        serverRepo.pendingSourceChecksums(for: immichIds)
    }
    
    func isAssetOnServer(checksum: String) -> Bool {
        serverRepo.isAssetOnServer(checksum: checksum)
    }
    
    func getServerAssetByChecksum(_ checksum: String) -> ServerAssetRecord? {
        serverRepo.getServerAssetByChecksum(checksum)
    }
    func getServerAssetByImmichId(_ immichId: String) -> ServerAssetRecord? {
        serverRepo.getServerAssetByImmichId(immichId)
    }
    func sourceChecksums(for immichIds: [String]) -> [String: String] {
        serverRepo.sourceChecksums(for: immichIds)
    }
    
    func serverOnlyAssets(syncedSince login: Date?) -> [RemoteAsset]? {
        serverRepo.serverOnlyAssets(syncedSince: login)
    }
    
    func savedServerOnlyAssets(syncedSince login: Date?) -> [RemoteAsset] {
        serverRepo.savedServerOnlyAssets(syncedSince: login)
    }
    
    func saveServerOnlyAssets(_ assets: [RemoteAsset]) {
        serverRepo.saveServerOnlyAssets(assets)
    }
    
    func getServerAssetsCacheCount() -> Int {
        serverRepo.getServerAssetsCacheCount()
    }
    
    @discardableResult
    func clearServerAssetsCache() -> Bool {
        serverRepo.clearServerAssetsCache()
    }
    
    @discardableResult
    func saveSyncMetadata(lastSyncTime: Date, syncType: String, userId: String, serverURL: String, totalAssets: Int, lastAck: String?, hasLivePhotoVideos: Bool) -> Bool {
        serverRepo.saveSyncMetadata(
            lastSyncTime: lastSyncTime, syncType: syncType, userId: userId, serverURL: serverURL,
            totalAssets: totalAssets, lastAck: lastAck, hasLivePhotoVideos: hasLivePhotoVideos
        )
    }
    
    func saveDetailsReceive(_ receive: AssetDetailsReceive?) -> Bool {
        serverRepo.saveDetailsReceive(receive)
    }

    func getSyncMetadata() -> SyncMetadata? {
        serverRepo.getSyncMetadata()
    }
    
    func serverChecksums(forICloudGuids guids: [String], ownerId: String) -> [VersionedServerChecksum] {
        serverRepo.serverChecksums(forICloudGuids: guids, ownerId: ownerId)
    }

    func serverChecksums(forFilenames filenames: [String], ownerId: String) -> [VersionedServerChecksum] {
        serverRepo.serverChecksums(forFilenames: filenames, ownerId: ownerId)
    }
    
    // MARK: - Favorite Sync Management
    
    func getUploadedAssetsFavoriteStatus() -> [UploadedAssetFavoriteInfo] {
        favoriteRepo.getUploadedAssetsFavoriteStatus()
    }
    
    func updateAssetFavoriteStatus(localIdentifier: String, isFavorite: Bool) {
        favoriteRepo.updateAssetFavoriteStatus(localIdentifier: localIdentifier, isFavorite: isFavorite)
    }
    
    func batchUpdateAssetFavoriteStatus(updates: [(localIdentifier: String, isFavorite: Bool)]) {
        favoriteRepo.batchUpdateAssetFavoriteStatus(updates: updates)
    }
    
    func getImmichId(for localIdentifier: String) -> String? {
        favoriteRepo.getImmichId(for: localIdentifier)
    }

    // MARK: - Backfill

    /// Resolves 'unknown' immich_id values in uploaded_assets by joining hash_cache and server_assets_cache.
    /// Should be called after a server sync completes so server_assets_cache is up to date.
    @discardableResult
    func backfillImmichIdsFromServerCache() -> Int {
        let resolved = uploadRepo.getResolvedImmichIdsFromServerCache()
        guard !resolved.isEmpty else { return 0 }
        uploadRepo.batchUpdateImmichIds(resolved)
        logInfo("Backfilled immich_id for \(resolved.count) background-uploaded assets", category: .database)
        return resolved.count
    }
}
