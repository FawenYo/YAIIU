import Foundation
import os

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
        onBatch: ([StreamAsset]) async throws -> Void
    ) async throws -> SyncStreamSummary
    func streamAssetMetadata(
        serverURL: String,
        apiKey: String,
        onBatch: (AssetMetadataChanges) throws -> Void
    ) async throws -> SyncStreamSummary
    func sendSyncAck(acks: [String], serverURL: String, apiKey: String) async throws
    func assetCheckpoint(serverURL: String, apiKey: String) async throws -> String?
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
    func saveDetailsReceive(_ receive: AssetDetailsReceive?) -> Bool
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
    private let waiterCount = OSAllocatedUnfairLock(initialState: 0)

    /// Whether others wait for their turn, so that long work can let them go first.
    nonisolated var hasWaiters: Bool { waiterCount.withLock { $0 > 0 } }

    func acquire() async {
        if held {
            waiterCount.withLock { $0 += 1 }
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
            waiterCount.withLock { $0 -= 1 }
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
    private var detailsTask: Task<Void, Never>?
    /// Guards `isSyncing` and `detailsTask`.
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

            // Both move the server's only checkpoint and write the same rows.
            let detailsTask = self.syncQueue.sync { self.detailsTask }
            detailsTask?.cancel()
            await detailsTask?.value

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
            let lacksDetails = (try? outcome.get())?.lacksDetails == true
            self.syncQueue.sync {
                self.isSyncing = false
                self.detailsTask = lacksDetails ? Task.detached(priority: .utility) {
                    await self.receiveDetails(serverURL: serverURL, apiKey: apiKey)
                } : nil
            }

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

        // Assets cached before an update lack what it added. Receiving all of them
        // again takes minutes in a large library, so `receiveDetails` does that
        // afterwards and this sync only brings what has changed.
        var hasLivePhotoVideos = true
        var detailsReceive: AssetDetailsReceive?
        if syncType == "delta", syncMetadata?.hasLivePhotoVideos == false {
            hasLivePhotoVideos = false
            detailsReceive = syncMetadata?.detailsReceive
            if detailsReceive == nil {
                do {
                    // The server has none when an earlier version of the app, which
                    // could not continue, was closed while it received every asset.
                    let checkpoint = try await apiService.assetCheckpoint(serverURL: serverURL, apiKey: apiKey)
                        ?? lastAck.flatMap { $0.hasPrefix("AssetV2|") ? $0 : nil }
                    detailsReceive = checkpoint.map { AssetDetailsReceive(syncCheckpoint: $0) }
                    // Without any checkpoint this stream brings every asset anyway.
                    hasLivePhotoVideos = checkpoint == nil
                } catch {
                    logWarning("Could not prepare to receive asset details; the next sync retries it: \(error.localizedDescription)", category: .sync)
                }
            }
            if let detailsReceive {
                try await apiService.sendSyncAck(
                    acks: [detailsReceive.syncCheckpoint], serverURL: serverURL, apiKey: apiKey
                )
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
        if let syncCheckpoint = assetSummary.acksByType["AssetV2"] {
            detailsReceive?.syncCheckpoint = syncCheckpoint
        }
        if let detailsReceive, !dbManager.saveDetailsReceive(detailsReceive) {
            throw SyncError.syncFailed(reason: "Failed to persist the progress of asset details")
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
            needsFullSync: false,
            lacksDetails: detailsReceive != nil
        )
    }

    /// Receives every asset again to fill in what an update added to the cache.
    /// Runs beside everything else and holds the gate only while it saves a batch.
    /// The next sync interrupts it; it then continues behind the last saved batch,
    /// as it does after the app was closed.
    private func receiveDetails(serverURL: String, apiKey: String) async {
        guard let metadata = dbManager.getSyncMetadata(), let receive = metadata.detailsReceive else { return }
        let startedAt = Date()
        var received = 0
        logInfo(
            "Receiving every server asset once more to fill in details added by an update"
                + (receive.position == nil ? "" : ", continuing where it stopped"),
            category: .sync
        )
        do {
            if let position = receive.position {
                try await apiService.sendSyncAck(acks: [position], serverURL: serverURL, apiKey: apiKey)
            } else {
                try await apiService.forgetAssetCheckpoint(serverURL: serverURL, apiKey: apiKey)
            }
            let summary = try await apiService.streamAssets(serverURL: serverURL, apiKey: apiKey) { batch in
                try await saveDetails(batch, userId: metadata.userId)
                received += batch.count
            }
            // The next sync is told to reset as well and starts over.
            guard summary.resetAck == nil else { return }
            if !summary.acks.isEmpty {
                try await apiService.sendSyncAck(acks: summary.acks, serverURL: serverURL, apiKey: apiKey)
            }
            try await saveDetails([], userId: metadata.userId, isComplete: true)
        } catch {
            let message = "Receiving asset details stopped after \(received) assets; the next sync continues"
            if error is CancellationError || Task.isCancelled {
                logDebug(message, category: .sync)
            } else {
                logWarning("\(message): \(error.localizedDescription)", category: .sync)
            }
            return
        }
        logInfo(
            "Received the details of all server assets: fetched=\(received), "
                + "elapsed=\(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s",
            category: .sync
        )
        await PhotoLibraryManager.shared.refreshServerAssets(serverChanged: true)
        // On its own, because the next sync waits for this one to end.
        Task { await LivePhotoLinkService.shared.queueMissingVideos() }
    }

    private func saveDetails(_ batch: [StreamAsset], userId: String?, isComplete: Bool = false) async throws {
        await ServerAssetVerificationGate.shared.acquire()
        let result = Result {
            try Task.checkCancellation()
            // The cache can have been cleared or changed to another account.
            guard let metadata = dbManager.getSyncMetadata(), metadata.userId == userId,
                  var receive = metadata.detailsReceive else { throw CancellationError() }
            _ = try persistAssetBatch(batch, syncType: "delta")
            receive.position = batch.last { $0.checkpoint != nil }?.checkpoint ?? receive.position
            guard dbManager.saveDetailsReceive(isComplete ? nil : receive) else {
                throw SyncError.syncFailed(reason: "Failed to persist the progress of asset details")
            }
        }
        await ServerAssetVerificationGate.shared.release()
        try result.get()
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
    /// Assets cached before an update still lack what it added to them.
    let lacksDetails: Bool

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
