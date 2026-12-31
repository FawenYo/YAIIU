import Foundation

// MARK: - Sync Progress

struct SyncProgress {
    let phase: SyncPhase
    let fetchedCount: Int
    let message: String

    enum SyncPhase {
        case connecting
        case fetchingUserInfo
        case fetchingAssets
        case processingAssets
        case savingToDatabase
    }
}

protocol ServerAssetSyncAPI {
    func getCurrentUser(serverURL: String, apiKey: String) async throws -> UserInfo
    func streamAssets(
        serverURL: String,
        apiKey: String,
        onBatch: ([StreamAsset]) throws -> Void
    ) async throws -> SyncStreamSummary
    func streamAssetMetadata(
        serverURL: String,
        apiKey: String,
        onBatch: (AssetMetadataChanges) throws -> Void
    ) async throws -> SyncStreamSummary
    func sendSyncAck(acks: [String], serverURL: String, apiKey: String) async throws
    func forgetAssetCheckpoint(serverURL: String, apiKey: String) async throws
}

protocol ServerAssetSyncStore {
    func invalidateHashChecksForServerChanges(checksums: [String], fullReset: Bool) -> Bool
    func isAssetOnServer(checksum: String) -> Bool
    func getServerAssetByImmichId(_ immichId: String) -> ServerAssetRecord?
    func getSyncMetadata() -> SyncMetadata?
    func clearServerAssetsCache() -> Bool
    func saveServerAssets(_ assets: [ServerAssetRecord], syncType: String) -> Bool
    func deleteServerAssets(_ immichIds: [String], retainingMetadata: Bool) -> Bool
    func applyMetadataChanges(_ changes: AssetMetadataChanges) -> Bool
    func pendingSourceChecksums(for immichIds: [String]) -> [String]
    func saveSyncMetadata(lastSyncTime: Date, syncType: String, userId: String, serverURL: String, totalAssets: Int, lastAck: String?, hasLivePhotoVideos: Bool) -> Bool
    func getServerAssetsCacheCount() -> Int
    func backfillImmichIdsFromServerCache() -> Int
}

extension ImmichAPIService: ServerAssetSyncAPI {}
extension DatabaseManager: ServerAssetSyncStore {}

/// Serializes Immich server-cache mutations with foreground hash verification.
/// A sync and a multi-resource check must never observe each other's partial state.
actor ServerAssetVerificationGate {
    static let shared = ServerAssetVerificationGate()

    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if held {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters.append(continuation)
            }
        } else {
            held = true
        }
    }

    func release() {
        if waiters.isEmpty {
            held = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

class ServerAssetSyncService {

    // MARK: - Checksum Conversion

    /// Converts a Base64-encoded checksum to lowercase hexadecimal string.
    /// Immich server returns checksums in Base64 format, but iOS app calculates SHA1 in hex format.
    static func convertBase64ToHex(_ base64String: String) -> String? {
        guard let data = Data(base64Encoded: base64String) else { return nil }
        // String(format:) allocates an autoreleased NSString per byte, which
        // accumulates across a full sync of every server asset.
        let digits = Array("0123456789abcdef".utf8)
        var hex = [UInt8]()
        hex.reserveCapacity(data.count * 2)
        for byte in data {
            hex.append(digits[Int(byte >> 4)])
            hex.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: hex, as: UTF8.self)
    }

    static let shared = ServerAssetSyncService()

    private let apiService: ServerAssetSyncAPI
    private let dbManager: ServerAssetSyncStore

    private var isSyncing = false
    private let syncQueue = DispatchQueue(label: "com.yaiiu.serverassetsync", qos: .userInitiated)

    init(
        apiService: ServerAssetSyncAPI = ImmichAPIService.shared,
        dbManager: ServerAssetSyncStore = DatabaseManager.shared
    ) {
        self.apiService = apiService
        self.dbManager = dbManager
    }

    private static func canonicalServerURL(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed) else {
            return trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if (components.scheme == "https" && components.port == 443)
            || (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        components.query = nil
        components.fragment = nil
        var normalizedPath = components.path
        while normalizedPath.count > 1 && normalizedPath.hasSuffix("/") {
            normalizedPath.removeLast()
        }
        components.path = normalizedPath == "/" ? "" : normalizedPath
        return components.string ?? trimmed.lowercased()
    }

    private func settingsServerURL(serverURL: String) -> String {
        // The external URL identifies the configured server; the active URL may
        // switch between internal and external hosts as Wi-Fi changes.
        UserDefaults.standard.string(forKey: "immich_server_url") ?? serverURL
    }

    // MARK: - Public Methods

    func syncServerAssets(
        serverURL: String,
        apiKey: String,
        progressHandler: ((SyncProgress) -> Void)? = nil,
        completion: @escaping (Result<SyncResult, Error>) -> Void
    ) {
        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else {
                await MainActor.run { completion(.failure(SyncError.syncFailed(reason: "Service deallocated"))) }
                return
            }

            let shouldProceed = self.syncQueue.sync { () -> Bool in
                guard !self.isSyncing else {
                    logDebug("Sync already in progress, skipping", category: .sync)
                    return false
                }
                self.isSyncing = true
                return true
            }

            guard shouldProceed else {
                await MainActor.run { completion(.failure(SyncError.syncInProgress)) }
                return
            }

            // Hold this gate across the complete stream transaction (including
            // reset retries) so no hash check can read intermediate cache rows.
            await ServerAssetVerificationGate.shared.acquire()

            let outcome: Result<SyncResult, Error>
            do {
                outcome = .success(try await self.performSync(
                    serverURL: serverURL,
                    apiKey: apiKey,
                    progressHandler: progressHandler
                ))
            } catch {
                logError("Sync failed: \(error.localizedDescription)", category: .sync)
                outcome = .failure(error)
            }

            // Release before reporting so a caller may start the next sync from its completion.
            await ServerAssetVerificationGate.shared.release()
            self.syncQueue.sync { self.isSyncing = false }

            await MainActor.run { completion(outcome) }
            if case .success(let result) = outcome {
                if result.upsertedCount > 0 || result.backfilledCount > 0 {
                    Task { await AlbumSyncService.shared.syncIfEnabled() }
                }
                Task {
                    await LivePhotoLinkService.shared.linkPendingPairs(serverURL: serverURL, apiKey: apiKey)
                    await LivePhotoLinkService.shared.queueMissingVideos()
                }
            }
        }
    }

    func checkAssetExistsLocally(checksum: String) -> Bool {
        return dbManager.isAssetOnServer(checksum: checksum)
    }

    func getLastSyncInfo() -> SyncMetadata? {
        return dbManager.getSyncMetadata()
    }

    @discardableResult
    func clearCache() -> Bool {
        let cleared = dbManager.clearServerAssetsCache()
        if cleared {
            logInfo("Server assets cache cleared", category: .sync)
        } else {
            logError("Failed to clear server assets cache", category: .sync)
        }
        return cleared
    }

    // MARK: - Private Methods

    private func reportProgress(_ progress: SyncProgress, handler: ((SyncProgress) -> Void)?) {
        guard let handler = handler else { return }
        DispatchQueue.main.async { handler(progress) }
    }

    /// Applies server changes batch by batch while the sync streams download,
    /// so memory is bounded by `ImmichAPIService.syncBatchSize`, not by library size.
    /// Checkpoints are acknowledged only after every batch and the sync metadata persist;
    /// an interrupted sync leaves `lastAck` unchanged and the next run replays it.
    private func performSync(
        serverURL: String,
        apiKey: String,
        progressHandler: ((SyncProgress) -> Void)?,
        resetRetryRemaining: Bool = true
    ) async throws -> SyncResult {
        logInfo("Starting server assets sync", category: .sync)
        reportProgress(SyncProgress(phase: .connecting, fetchedCount: 0, message: ""), handler: progressHandler)
        reportProgress(SyncProgress(phase: .fetchingUserInfo, fetchedCount: 0, message: ""), handler: progressHandler)

        let userInfo = try await apiService.getCurrentUser(serverURL: serverURL, apiKey: apiKey)
        let userId = userInfo.id

        let syncMetadata = dbManager.getSyncMetadata()
        let normalizedServerURL = Self.canonicalServerURL(settingsServerURL(serverURL: serverURL))
        let cacheMatchesSession = syncMetadata?.userId == userId
            && (syncMetadata?.serverURL == nil
                || syncMetadata?.serverURL.map(Self.canonicalServerURL) == normalizedServerURL)
        let lastAck = cacheMatchesSession ? syncMetadata?.lastAck : nil
        let syncType = lastAck == nil ? "full" : "delta"

        reportProgress(SyncProgress(phase: .fetchingAssets, fetchedCount: 0, message: ""), handler: progressHandler)

        // A full sync rebuilds the cache from the stream. Invalidate before any
        // cache mutation so a crash can never strand an old negative match.
        if syncType == "full" {
            guard dbManager.invalidateHashChecksForServerChanges(checksums: [], fullReset: true) else {
                throw SyncError.syncFailed(reason: "Failed to persist hash verification invalidations")
            }
            guard clearCache() else {
                throw SyncError.syncFailed(reason: "Failed to clear server cache before full sync")
            }
        }

        var hasLivePhotoVideos = true
        if syncType == "delta", syncMetadata?.hasLivePhotoVideos == false {
            do {
                try await apiService.forgetAssetCheckpoint(serverURL: serverURL, apiKey: apiKey)
                logInfo("Receiving every server asset once more to fill in details added by an update", category: .sync)
            } catch {
                hasLivePhotoVideos = false
                logWarning("Could not request every server asset again; the next sync retries it: \(error.localizedDescription)", category: .sync)
            }
        }

        var fetchedCount = 0
        var upsertedCount = 0
        var deletedCount = 0
        let assetSummary = try await apiService.streamAssets(serverURL: serverURL, apiKey: apiKey) { batch in
            let applied = try persistAssetBatch(batch, syncType: syncType)
            fetchedCount += batch.count
            upsertedCount += applied.upserted
            deletedCount += applied.deleted
            reportProgress(
                SyncProgress(phase: .fetchingAssets, fetchedCount: fetchedCount, message: ""),
                handler: progressHandler
            )
        }
        if let resetAck = assetSummary.resetAck {
            return try await restartAfterServerReset(
                resetAck: resetAck,
                serverURL: serverURL,
                apiKey: apiKey,
                progressHandler: progressHandler,
                resetRetryRemaining: resetRetryRemaining
            )
        }

        reportProgress(
            SyncProgress(phase: .savingToDatabase, fetchedCount: fetchedCount, message: ""),
            handler: progressHandler
        )

        // Metadata runs after assets so its UPDATEs find the rows they target.
        // Events for assets the asset stream did not deliver (uploaded after it
        // was read, or trashed) are staged and merged when the row arrives.
        var metadataUpserts = 0
        var metadataDeletes = 0
        let metadataSummary = try await apiService.streamAssetMetadata(serverURL: serverURL, apiKey: apiKey) { changes in
            try persistMetadataBatch(changes, syncType: syncType)
            metadataUpserts += changes.iCloudIdUpserts.count + changes.sourceChecksumUpserts.count
            metadataDeletes += changes.iCloudIdDeletes.count
        }
        if let resetAck = metadataSummary.resetAck {
            return try await restartAfterServerReset(
                resetAck: resetAck,
                serverURL: serverURL,
                apiKey: apiKey,
                progressHandler: progressHandler,
                resetRetryRemaining: resetRetryRemaining
            )
        }

        let acks = Array(Set(assetSummary.acks + metadataSummary.acks)).sorted()
        let newAck = acks.last
        guard dbManager.saveSyncMetadata(
            lastSyncTime: Date(),
            syncType: syncType,
            userId: userId,
            serverURL: normalizedServerURL,
            totalAssets: dbManager.getServerAssetsCacheCount(),
            lastAck: newAck ?? lastAck,
            hasLivePhotoVideos: hasLivePhotoVideos
        ) else {
            throw SyncError.syncFailed(reason: "Failed to persist sync metadata")
        }

        if !acks.isEmpty {
            try await apiService.sendSyncAck(acks: acks, serverURL: serverURL, apiKey: apiKey)
        }

        let backfilledCount = dbManager.backfillImmichIdsFromServerCache()
        let total = dbManager.getServerAssetsCacheCount()
        logInfo(
            "Sync completed: type=\(syncType), total=\(total), fetched=\(fetchedCount), assetUpserts=\(upsertedCount), "
                + "backfilled=\(backfilledCount), assetDeletes=\(deletedCount), metadataUpserts=\(metadataUpserts), "
                + "metadataDeletes=\(metadataDeletes), acks=\(acks.count)",
            category: .sync
        )

        return SyncResult(
            syncType: syncType,
            totalAssets: total,
            upsertedCount: upsertedCount,
            backfilledCount: backfilledCount,
            deletedCount: deletedCount,
            metadataChangeCount: metadataUpserts + metadataDeletes,
            needsFullSync: false
        )
    }

    /// Batches already written before a reset are discarded by the cache clear.
    private func restartAfterServerReset(
        resetAck: String,
        serverURL: String,
        apiKey: String,
        progressHandler: ((SyncProgress) -> Void)?,
        resetRetryRemaining: Bool
    ) async throws -> SyncResult {
        guard resetRetryRemaining else {
            throw SyncError.repeatedServerReset
        }
        guard dbManager.invalidateHashChecksForServerChanges(checksums: [], fullReset: true) else {
            throw SyncError.syncFailed(reason: "Failed to invalidate hash checks before reset")
        }
        guard clearCache() else {
            throw SyncError.syncFailed(reason: "Failed to clear server cache before reset retry")
        }
        try await apiService.sendSyncAck(acks: [resetAck], serverURL: serverURL, apiKey: apiKey)
        return try await performSync(
            serverURL: serverURL,
            apiKey: apiKey,
            progressHandler: progressHandler,
            resetRetryRemaining: false
        )
    }

    private func persistAssetBatch(
        _ batch: [StreamAsset],
        syncType: String
    ) throws -> (upserted: Int, deleted: Int) {
        let isDelta = syncType == "delta"
        var trashedIds: [String] = []
        var purgedIds: [String] = []
        var records: [ServerAssetRecord] = []
        records.reserveCapacity(batch.count)
        var affectedChecksums = Set<String>()

        func addChecksums(_ asset: ServerAssetRecord?) {
            guard let asset else { return }
            affectedChecksums.insert(asset.checksum)
            if let sourceChecksum = asset.sourceChecksum {
                affectedChecksums.insert(sourceChecksum)
            }
        }

        for asset in batch {
            if asset.isDeleted {
                if asset.deleteEvent {
                    purgedIds.append(asset.id)
                } else {
                    trashedIds.append(asset.id)
                }
                if isDelta {
                    addChecksums(dbManager.getServerAssetByImmichId(asset.id))
                }
                continue
            }
            guard let serverChecksum = Self.convertBase64ToHex(asset.checksum) else {
                logWarning("Failed to convert checksum for asset \(asset.id): \(asset.checksum)", category: .sync)
                continue
            }
            let existing = isDelta ? dbManager.getServerAssetByImmichId(asset.id) : nil
            // iCloud IDs and source checksums come from the metadata stream (this
            // sync's, or one staged earlier); the upsert's COALESCE keeps cached values.
            var record = ServerAssetRecord(
                immichId: asset.id,
                checksum: serverChecksum,
                sourceChecksum: existing?.sourceChecksum,
                originalFilename: asset.originalFileName,
                assetType: asset.type,
                updatedAt: asset.fileCreatedAt,
                iCloudId: nil,
                ownerId: asset.ownerId
            )
            record.livePhotoVideoId = asset.livePhotoVideoId
            record.display = asset.display
            if isDelta, existing?.checksum != record.checksum {
                addChecksums(existing)
                addChecksums(record)
            }
            records.append(record)
        }

        if isDelta {
            // Saving merges metadata staged by an earlier sync, which can attach
            // a source checksum the hash cache has already judged as absent.
            affectedChecksums.formUnion(dbManager.pendingSourceChecksums(for: records.map(\.immichId)))
            guard dbManager.invalidateHashChecksForServerChanges(
                checksums: Array(affectedChecksums),
                fullReset: false
            ) else {
                throw SyncError.syncFailed(reason: "Failed to persist hash verification invalidations")
            }
        }

        if !records.isEmpty, !dbManager.saveServerAssets(records, syncType: syncType) {
            throw SyncError.syncFailed(reason: "Failed to persist server asset upserts")
        }
        if !trashedIds.isEmpty, !dbManager.deleteServerAssets(trashedIds, retainingMetadata: true) {
            throw SyncError.syncFailed(reason: "Failed to persist server asset deletions")
        }
        if !purgedIds.isEmpty, !dbManager.deleteServerAssets(purgedIds, retainingMetadata: false) {
            throw SyncError.syncFailed(reason: "Failed to persist server asset deletions")
        }
        return (records.count, trashedIds.count + purgedIds.count)
    }

    private func persistMetadataBatch(_ changes: AssetMetadataChanges, syncType: String) throws {
        // A metadata-only iCloud ID update does not change resource bytes;
        // only a changed source checksum invalidates hash verification.
        if syncType == "delta" {
            var affectedChecksums = Set<String>()
            for (id, newChecksum) in changes.sourceChecksumUpserts {
                let existing = dbManager.getServerAssetByImmichId(id)
                if existing?.sourceChecksum != newChecksum {
                    if let existing {
                        affectedChecksums.insert(existing.checksum)
                        if let sourceChecksum = existing.sourceChecksum {
                            affectedChecksums.insert(sourceChecksum)
                        }
                    }
                    affectedChecksums.insert(newChecksum)
                }
            }
            guard dbManager.invalidateHashChecksForServerChanges(
                checksums: Array(affectedChecksums),
                fullReset: false
            ) else {
                throw SyncError.syncFailed(reason: "Failed to persist hash verification invalidations")
            }
        }

        guard dbManager.applyMetadataChanges(changes) else {
            throw SyncError.syncFailed(reason: "Failed to persist asset metadata updates")
        }
    }

}

// MARK: - Data Models

struct SyncResult {
    let syncType: String
    let totalAssets: Int
    let upsertedCount: Int
    let backfilledCount: Int
    let deletedCount: Int
    let metadataChangeCount: Int
    let needsFullSync: Bool

    var hasChanges: Bool { upsertedCount + backfilledCount + deletedCount + metadataChangeCount > 0 }
}


enum SyncError: LocalizedError {
    case syncInProgress
    case syncFailed(reason: String)
    case repeatedServerReset

    var errorDescription: String? {
        switch self {
        case .syncInProgress:
            return "Sync already in progress"
        case .syncFailed(let reason):
            return "Sync failed: \(reason)"
        case .repeatedServerReset:
            return "Sync failed: Server requested another reset after rebuilding the sync checkpoint"
        }
    }
}
