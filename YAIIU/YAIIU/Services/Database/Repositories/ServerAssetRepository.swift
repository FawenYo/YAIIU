import Foundation
import SQLite3

final class ServerAssetRepository {
    private let connection: SQLiteConnection
    
    init(connection: SQLiteConnection = .shared) {
        self.connection = connection
    }
    
    // MARK: - Save Methods
    
    @discardableResult
    func saveServerAssets(_ assets: [ServerAssetRecord], syncType: String = "full") -> Bool {
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return false }
            
            logDebug("Saving \(assets.count) server assets to cache (sync type: \(syncType))", category: .database)
            
            guard self.connection.beginTransaction() else {
                logError("Failed to begin server asset transaction: \(self.connection.lastErrorMessage)", category: .database)
                return false
            }
            var failed = false
            
            let sql = """
            INSERT INTO server_assets_cache
            (immich_id, checksum, source_checksum, original_filename, asset_type, updated_at, synced_at, icloud_id, owner_id, live_photo_video_id,
             visibility, is_favorite, width, height, duration_ms, image_version)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(immich_id) DO UPDATE SET
                checksum = excluded.checksum,
                source_checksum = COALESCE(excluded.source_checksum, server_assets_cache.source_checksum),
                original_filename = excluded.original_filename,
                asset_type = excluded.asset_type,
                updated_at = excluded.updated_at,
                synced_at = excluded.synced_at,
                icloud_id = COALESCE(excluded.icloud_id, server_assets_cache.icloud_id),
                owner_id = COALESCE(excluded.owner_id, server_assets_cache.owner_id),
                live_photo_video_id = excluded.live_photo_video_id,
                visibility = excluded.visibility,
                is_favorite = excluded.is_favorite,
                width = excluded.width,
                height = excluded.height,
                duration_ms = excluded.duration_ms,
                image_version = excluded.image_version;
            """
            
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                self.connection.rollbackTransaction()
                logError("Failed to prepare server asset upsert: \(self.connection.lastErrorMessage)", category: .database)
                return false
            }
            let syncTime = Date().timeIntervalSince1970

            for asset in assets {
                // Bridged NSString utf8String buffers are autoreleased; without a
                // per-row pool a full sync retains one per bound column until return.
                let stepped = autoreleasepool { () -> Bool in
                    sqlite3_bind_text(statement, 1, (asset.immichId as NSString).utf8String, -1, nil)
                    sqlite3_bind_text(statement, 2, (asset.checksum as NSString).utf8String, -1, nil)

                    if let sourceChecksum = asset.sourceChecksum {
                        sqlite3_bind_text(statement, 3, (sourceChecksum as NSString).utf8String, -1, nil)
                    } else {
                        sqlite3_bind_null(statement, 3)
                    }

                    if let filename = asset.originalFilename {
                        sqlite3_bind_text(statement, 4, (filename as NSString).utf8String, -1, nil)
                    } else {
                        sqlite3_bind_null(statement, 4)
                    }

                    if let type = asset.assetType {
                        sqlite3_bind_text(statement, 5, (type as NSString).utf8String, -1, nil)
                    } else {
                        sqlite3_bind_null(statement, 5)
                    }

                    if let updatedAt = asset.updatedAt {
                        sqlite3_bind_text(statement, 6, (updatedAt as NSString).utf8String, -1, nil)
                    } else {
                        sqlite3_bind_null(statement, 6)
                    }

                    sqlite3_bind_double(statement, 7, syncTime)

                    if let iCloudId = asset.iCloudId {
                        sqlite3_bind_text(statement, 8, (iCloudId as NSString).utf8String, -1, nil)
                    } else {
                        sqlite3_bind_null(statement, 8)
                    }

                    if let ownerId = asset.ownerId {
                        sqlite3_bind_text(statement, 9, (ownerId as NSString).utf8String, -1, nil)
                    } else {
                        sqlite3_bind_null(statement, 9)
                    }

                    if let videoId = asset.livePhotoVideoId {
                        sqlite3_bind_text(statement, 10, (videoId as NSString).utf8String, -1, nil)
                    } else {
                        sqlite3_bind_null(statement, 10)
                    }

                    // Unbound parameters are NULL.
                    if let display = asset.display {
                        if let visibility = display.visibility {
                            sqlite3_bind_text(statement, 11, (visibility as NSString).utf8String, -1, nil)
                        }
                        sqlite3_bind_int(statement, 12, display.isFavorite ? 1 : 0)
                        let numbers = [display.width, display.height, display.durationMilliseconds]
                        for (index, number) in numbers.enumerated() {
                            if let number { sqlite3_bind_int64(statement, Int32(13 + index), Int64(number)) }
                        }
                        if let version = display.imageVersion { sqlite3_bind_int64(statement, 16, version) }
                    }
                    return sqlite3_step(statement) == SQLITE_DONE
                }
                if !stepped {
                    failed = true
                    logError("Failed to save server asset: \(self.connection.lastErrorMessage)", category: .database)
                    break
                }

                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            sqlite3_finalize(statement)

            if failed || !self.mergePendingMetadata() {
                self.connection.rollbackTransaction()
                return false
            }

            guard self.connection.commitTransaction() else {
                logError("Failed to commit server asset upserts: \(self.connection.lastErrorMessage)", category: .database)
                self.connection.rollbackTransaction()
                return false
            }
            logDebug("Server assets cache updated successfully", category: .database)
            return true
        }
    }
    
    /// Applies staged metadata to rows that now exist, then drops it. Staged
    /// values are newer than the AssetV2 upsert, which never carries metadata.
    private func mergePendingMetadata() -> Bool {
        let statements = [
            """
            UPDATE server_assets_cache SET
                icloud_id = COALESCE(
                    (SELECT p.icloud_id FROM server_asset_metadata_pending p
                     WHERE p.immich_id = server_assets_cache.immich_id),
                    icloud_id),
                source_checksum = COALESCE(
                    (SELECT p.source_checksum FROM server_asset_metadata_pending p
                     WHERE p.immich_id = server_assets_cache.immich_id),
                    source_checksum),
                adjustment_version = COALESCE(
                    (SELECT p.adjustment_version FROM server_asset_metadata_pending p
                     WHERE p.immich_id = server_assets_cache.immich_id),
                    adjustment_version)
            WHERE immich_id IN (SELECT immich_id FROM server_asset_metadata_pending);
            """,
            // EXISTS probes the unique immich_id index per pending row; an IN
            // subquery materializes every cached ID on each batch.
            """
            DELETE FROM server_asset_metadata_pending
            WHERE EXISTS (SELECT 1 FROM server_assets_cache s
                          WHERE s.immich_id = server_asset_metadata_pending.immich_id);
            """,
        ]
        for sql in statements where sqlite3_exec(connection.db, sql, nil, nil, nil) != SQLITE_OK {
            logError("Failed to merge pending server metadata: \(connection.lastErrorMessage)", category: .database)
            return false
        }
        return true
    }

    /// Source checksums staged for assets that are not cached yet. Callers
    /// invalidate them before `saveServerAssets` merges them into the cache.
    func pendingSourceChecksums(for immichIds: [String]) -> [String] {
        guard !immichIds.isEmpty else { return [] }
        connection.ensureInitialized()
        var result: [String] = []
        let chunkSize = 500
        for chunkStart in stride(from: 0, to: immichIds.count, by: chunkSize) {
            let chunk = Array(immichIds[chunkStart..<min(chunkStart + chunkSize, immichIds.count)])
            connection.dbQueue.sync { [weak self] in
                guard let self else { return }
                let values = Array(repeating: "(?)", count: chunk.count).joined(separator: ",")
                let sql = """
                SELECT source_checksum FROM server_asset_metadata_pending
                WHERE immich_id IN (VALUES \(values)) AND source_checksum IS NOT NULL;
                """
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                    logError("Failed to prepare pending checksum lookup: \(self.connection.lastErrorMessage)", category: .database)
                    return
                }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                for (index, immichId) in chunk.enumerated() {
                    _ = immichId.withCString { value in
                        sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
                    }
                }
                while sqlite3_step(statement) == SQLITE_ROW {
                    result.append(String(cString: sqlite3_column_text(statement, 0)))
                }
            }
        }
        return result
    }

    @discardableResult
    func updateICloudIds(_ iCloudIdsByImmichId: [String: String]) -> Bool {
        applyMetadataChanges(AssetMetadataChanges(iCloudIdUpserts: iCloudIdsByImmichId))
    }

    @discardableResult
    func clearICloudIds(for immichIds: Set<String>) -> Bool {
        applyMetadataChanges(AssetMetadataChanges(iCloudIdDeletes: immichIds))
    }

    /// Attach source checksums delivered by AssetMetadataV1 events. Values for
    /// rows missing from the cache are staged in `server_asset_metadata_pending`.
    @discardableResult
    func updateSourceChecksums(_ sourceChecksumsByImmichId: [String: String]) -> Bool {
        applyMetadataChanges(AssetMetadataChanges(sourceChecksumUpserts: sourceChecksumsByImmichId))
    }

    /// Attach PhotoKit adjustment versions derived from AssetMetadataV1 events.
    /// Like a source checksum, a version describes the asset's immutable bytes,
    /// so a later metadata value without one does not clear it.
    @discardableResult
    func updateAdjustmentVersions(_ adjustmentVersionsByImmichId: [String: String]) -> Bool {
        applyMetadataChanges(AssetMetadataChanges(adjustmentVersionUpserts: adjustmentVersionsByImmichId))
    }

    /// Applies one metadata batch in a single transaction. The updates touch
    /// the same rows and index pages, so one commit writes each page once.
    /// Values for rows missing from the cache are staged in
    /// `server_asset_metadata_pending` for saveServerAssets to merge.
    @discardableResult
    func applyMetadataChanges(_ changes: AssetMetadataChanges) -> Bool {
        guard !changes.iCloudIdUpserts.isEmpty || !changes.iCloudIdDeletes.isEmpty
            || !changes.sourceChecksumUpserts.isEmpty || !changes.adjustmentVersionUpserts.isEmpty
        else { return true }

        return connection.dbQueue.sync {
            guard connection.beginTransaction() else {
                logError("Failed to begin metadata transaction: \(connection.lastErrorMessage)", category: .database)
                return false
            }
            let applied = setMetadataColumnLocked("icloud_id", values: changes.iCloudIdUpserts)
                && clearICloudIdsLocked(changes.iCloudIdDeletes)
                && setMetadataColumnLocked("source_checksum", values: changes.sourceChecksumUpserts)
                && setMetadataColumnLocked("adjustment_version", values: changes.adjustmentVersionUpserts)
            guard applied else {
                connection.rollbackTransaction()
                return false
            }
            guard connection.commitTransaction() else {
                logError("Failed to commit metadata updates: \(connection.lastErrorMessage)", category: .database)
                connection.rollbackTransaction()
                return false
            }
            return true
        }
    }

    /// `column` must be a fixed column name present in both the cache and the
    /// pending table; it is interpolated into SQL. Runs inside the caller's
    /// transaction on dbQueue.
    private func setMetadataColumnLocked(_ column: String, values: [String: String]) -> Bool {
        guard !values.isEmpty else { return true }
        let pendingSql = """
        INSERT INTO server_asset_metadata_pending (immich_id, \(column)) VALUES (?2, ?1)
        ON CONFLICT(immich_id) DO UPDATE SET \(column) = excluded.\(column);
        """
        return stepEachLocked(
            column: column,
            sql: "UPDATE server_assets_cache SET \(column) = ?1 WHERE immich_id = ?2;",
            pendingSql: pendingSql,
            rows: values.map { ($0.key, $0.value as String?) }
        )
    }

    private func clearICloudIdsLocked(_ immichIds: Set<String>) -> Bool {
        guard !immichIds.isEmpty else { return true }
        return stepEachLocked(
            column: "icloud_id",
            sql: "UPDATE server_assets_cache SET icloud_id = NULL WHERE immich_id = ?2;",
            pendingSql: "UPDATE server_asset_metadata_pending SET icloud_id = NULL WHERE immich_id = ?2;",
            rows: immichIds.map { ($0, nil) }
        )
    }

    /// Both statements bind the value as ?1 and the immich ID as ?2. A row
    /// missing from the cache falls through to `pendingSql`.
    private func stepEachLocked(column: String, sql: String, pendingSql: String, rows: [(String, String?)]) -> Bool {
        var statement: OpaquePointer?
        var pendingStatement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
            sqlite3_finalize(pendingStatement)
        }
        guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_prepare_v2(connection.db, pendingSql, -1, &pendingStatement, nil) == SQLITE_OK else {
            logError("Failed to prepare \(column) updates: \(connection.lastErrorMessage)", category: .database)
            return false
        }

        func run(_ statement: OpaquePointer?, immichId: String, value: String?) -> Bool {
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            if let value {
                sqlite3_bind_text(statement, 1, (value as NSString).utf8String, -1, nil)
            }
            sqlite3_bind_text(statement, 2, (immichId as NSString).utf8String, -1, nil)
            return sqlite3_step(statement) == SQLITE_DONE
        }

        for (immichId, value) in rows {
            let stepped = autoreleasepool { () -> Bool in
                guard run(statement, immichId: immichId, value: value) else { return false }
                guard sqlite3_changes(connection.db) == 0 else { return true }
                return run(pendingStatement, immichId: immichId, value: value)
            }
            if !stepped {
                logError("Failed to update \(column): \(connection.lastErrorMessage)", category: .database)
                return false
            }
        }
        return true
    }

    /// Cached metadata of each server asset, plus the version of the local
    /// hash whose bytes equal it, which proves the PhotoKit version those
    /// bytes were read at. Receipts alone do not: the asset may have been
    /// edited after upload. Assets missing from the cache are absent.
    func metadataStates(for immichIds: [String]) -> [String: ServerMetadataState] {
        guard !immichIds.isEmpty else { return [:] }
        connection.ensureInitialized()
        var result: [String: ServerMetadataState] = [:]
        let chunkSize = 500
        for chunkStart in stride(from: 0, to: immichIds.count, by: chunkSize) {
            let chunk = Array(immichIds[chunkStart..<min(chunkStart + chunkSize, immichIds.count)])
            connection.dbQueue.sync { [weak self] in
                guard let self else { return }
                let values = Array(repeating: "(?)", count: chunk.count).joined(separator: ",")
                let sql = """
                SELECT s.immich_id, s.icloud_id, s.adjustment_version,
                    (SELECT h.asset_adjustment_version
                     FROM uploaded_assets u JOIN hash_cache h ON h.asset_id = u.asset_id
                     WHERE u.immich_id = s.immich_id
                       AND h.asset_adjustment_version IS NOT NULL
                       AND h.sha1_hash = COALESCE(s.source_checksum, s.checksum)
                     LIMIT 1)
                FROM server_assets_cache s
                WHERE s.immich_id IN (VALUES \(values));
                """
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                    logError("Failed to prepare metadata state lookup: \(self.connection.lastErrorMessage)", category: .database)
                    return
                }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                for (index, immichId) in chunk.enumerated() {
                    _ = immichId.withCString { value in
                        sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
                    }
                }
                while sqlite3_step(statement) == SQLITE_ROW {
                    let immichId = String(cString: sqlite3_column_text(statement, 0))
                    result[immichId] = ServerMetadataState(
                        iCloudId: sqlite3_column_text(statement, 1).map { String(cString: $0) },
                        adjustmentVersion: sqlite3_column_text(statement, 2).map { String(cString: $0) },
                        provenAdjustmentVersion: sqlite3_column_text(statement, 3).map { String(cString: $0) }
                    )
                }
            }
        }
        return result
    }

    /// Returns source checksums held by the cache for the given assets.
    /// Missing rows and rows without a checksum are omitted.
    func sourceChecksums(for immichIds: [String]) -> [String: String] {
        guard !immichIds.isEmpty else { return [:] }
        connection.ensureInitialized()
        var result: [String: String] = [:]
        let chunkSize = 500
        for chunkStart in stride(from: 0, to: immichIds.count, by: chunkSize) {
            let chunk = Array(immichIds[chunkStart..<min(chunkStart + chunkSize, immichIds.count)])
            connection.dbQueue.sync { [weak self] in
                guard let self else { return }
                let values = Array(repeating: "(?)", count: chunk.count).joined(separator: ",")
                let sql = """
                SELECT immich_id, source_checksum
                FROM server_assets_cache
                WHERE immich_id IN (VALUES \(values)) AND source_checksum IS NOT NULL;
                """
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                    logError("Failed to prepare source checksum lookup: \(self.connection.lastErrorMessage)", category: .database)
                    return
                }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                for (index, immichId) in chunk.enumerated() {
                    _ = immichId.withCString { value in
                        sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
                    }
                }
                while sqlite3_step(statement) == SQLITE_ROW {
                    let immichId = String(cString: sqlite3_column_text(statement, 0))
                    if let checksum = sqlite3_column_text(statement, 1).map({ String(cString: $0) }) {
                        result[immichId] = checksum
                    }
                }
            }
        }
        return result
    }

    // MARK: - Delete Methods
    
    /// `retainingMetadata` is for trashed assets: their iCloud ID and source
    /// checksum move to `server_asset_metadata_pending` so a restore (an AssetV2
    /// upsert, with no metadata event) gets them back. A permanent delete drops
    /// any staged metadata for the asset.
    @discardableResult
    func deleteServerAssets(_ immichIds: [String], retainingMetadata: Bool = false) -> Bool {
        guard !immichIds.isEmpty else { return true }
        let statements = [
            retainingMetadata
                ? """
                INSERT INTO server_asset_metadata_pending (immich_id, icloud_id, source_checksum, adjustment_version)
                SELECT immich_id, icloud_id, source_checksum, adjustment_version FROM server_assets_cache
                WHERE immich_id = ?
                  AND (icloud_id IS NOT NULL OR source_checksum IS NOT NULL OR adjustment_version IS NOT NULL)
                ON CONFLICT(immich_id) DO UPDATE SET
                    icloud_id = excluded.icloud_id,
                    source_checksum = excluded.source_checksum,
                    adjustment_version = excluded.adjustment_version;
                """
                : "DELETE FROM server_asset_metadata_pending WHERE immich_id = ?;",
            "DELETE FROM server_assets_cache WHERE immich_id = ?;",
            // The caller rechecks photos by cached checksum, which misses assets the
            // cache does not hold: a background upload deleted before the next sync,
            // or one repeated while the asset was in the trash. Only the upload
            // receipt links those to a photo.
            """
            UPDATE hash_cache SET checked_at = NULL
            WHERE asset_id IN (SELECT asset_id FROM uploaded_assets WHERE immich_id = ?);
            """,
            // A completed job without a receipt blocks tracking of its replacement.
            // The + keeps SQLite from scanning every completed job for each ID.
            """
            DELETE FROM upload_jobs
            WHERE +status = 'completed' AND (asset_id, resource_type) IN (
                SELECT asset_id, resource_type FROM uploaded_assets WHERE immich_id = ?
            );
            """,
            // A stale receipt would mask the server deletion.
            "DELETE FROM uploaded_assets WHERE immich_id = ?;",
        ]

        return connection.dbQueue.sync {
            logDebug("Deleting \(immichIds.count) assets from server cache", category: .database)
            guard connection.beginTransaction() else {
                logError("Failed to begin server asset delete transaction: \(connection.lastErrorMessage)", category: .database)
                return false
            }
            guard statements.allSatisfy({ runLocked($0, forEach: immichIds) }) else {
                connection.rollbackTransaction()
                return false
            }
            guard connection.commitTransaction() else {
                logError("Failed to commit server asset deletes: \(connection.lastErrorMessage)", category: .database)
                connection.rollbackTransaction()
                return false
            }
            return true
        }
    }

    /// Runs a statement whose only parameter is the immich ID, once per ID,
    /// inside the caller's transaction on dbQueue.
    private func runLocked(_ sql: String, forEach immichIds: [String]) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
            logError("Failed to prepare server asset delete: \(connection.lastErrorMessage)", category: .database)
            return false
        }
        for immichId in immichIds {
            let stepped = autoreleasepool { () -> Bool in
                sqlite3_bind_text(statement, 1, (immichId as NSString).utf8String, -1, nil)
                return sqlite3_step(statement) == SQLITE_DONE
            }
            guard stepped else {
                logError("Failed to delete server asset: \(connection.lastErrorMessage)", category: .database)
                return false
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        return true
    }
    
    // MARK: - Query Methods
    
    /// Rows are matched by source checksum first, then by server checksum for
    /// rows without one (equivalent to COALESCE(source_checksum, checksum) = ?
    /// while keeping both branches on their expression-free indexes).
    func isAssetOnServer(checksum: String) -> Bool {
        var exists = false
        
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }
            
            let sql = """
            SELECT 1 FROM server_assets_cache WHERE source_checksum = ?
            UNION ALL
            SELECT 1 FROM server_assets_cache WHERE checksum = ? AND source_checksum IS NULL
            LIMIT 1;
            """
            var statement: OpaquePointer?
            
            if sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK {
                sqlite3_bind_text(statement, 1, (checksum as NSString).utf8String, -1, nil)
                sqlite3_bind_text(statement, 2, (checksum as NSString).utf8String, -1, nil)
                
                exists = sqlite3_step(statement) == SQLITE_ROW
            }
            sqlite3_finalize(statement)
        }
        
        return exists
    }
    
    func getServerAssetByChecksum(_ checksum: String) -> ServerAssetRecord? {
        var asset: ServerAssetRecord?
        
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }
            
            let sql = """
            SELECT immich_id, checksum, source_checksum, original_filename, asset_type, updated_at, icloud_id, owner_id
            FROM server_assets_cache WHERE source_checksum = ?
            UNION ALL
            SELECT immich_id, checksum, source_checksum, original_filename, asset_type, updated_at, icloud_id, owner_id
            FROM server_assets_cache WHERE checksum = ? AND source_checksum IS NULL
            LIMIT 1;
            """
            var statement: OpaquePointer?

            if sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK {
                sqlite3_bind_text(statement, 1, (checksum as NSString).utf8String, -1, nil)
                sqlite3_bind_text(statement, 2, (checksum as NSString).utf8String, -1, nil)

                if sqlite3_step(statement) == SQLITE_ROW {
                    asset = ServerAssetRecord(
                        immichId: String(cString: sqlite3_column_text(statement, 0)),
                        checksum: String(cString: sqlite3_column_text(statement, 1)),
                        sourceChecksum: sqlite3_column_text(statement, 2).map { String(cString: $0) },
                        originalFilename: sqlite3_column_text(statement, 3).map { String(cString: $0) },
                        assetType: sqlite3_column_text(statement, 4).map { String(cString: $0) },
                        updatedAt: sqlite3_column_text(statement, 5).map { String(cString: $0) },
                        iCloudId: sqlite3_column_text(statement, 6).map { String(cString: $0) },
                        ownerId: sqlite3_column_text(statement, 7).map { String(cString: $0) }
                    )
                }
            }
            sqlite3_finalize(statement)
        }
        
        return asset
    }
    func getServerAssetByImmichId(_ immichId: String) -> ServerAssetRecord? {
        var asset: ServerAssetRecord?

        connection.dbQueue.sync { [weak self] in
            guard let self else { return }

            let sql = "SELECT immich_id, checksum, source_checksum, original_filename, asset_type, updated_at, icloud_id, owner_id FROM server_assets_cache WHERE immich_id = ? LIMIT 1;"
            var statement: OpaquePointer?

            if sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK {
                sqlite3_bind_text(statement, 1, (immichId as NSString).utf8String, -1, nil)

                if sqlite3_step(statement) == SQLITE_ROW {
                    asset = ServerAssetRecord(
                        immichId: String(cString: sqlite3_column_text(statement, 0)),
                        checksum: String(cString: sqlite3_column_text(statement, 1)),
                        sourceChecksum: sqlite3_column_text(statement, 2).map { String(cString: $0) },
                        originalFilename: sqlite3_column_text(statement, 3).map { String(cString: $0) },
                        assetType: sqlite3_column_text(statement, 4).map { String(cString: $0) },
                        updatedAt: sqlite3_column_text(statement, 5).map { String(cString: $0) },
                        iCloudId: sqlite3_column_text(statement, 6).map { String(cString: $0) },
                        ownerId: sqlite3_column_text(statement, 7).map { String(cString: $0) }
                    )
                }
            }
            sqlite3_finalize(statement)
        }

        return asset
    }

    
    /// Server assets owned by `ownerId` whose iCloud ID names one of these
    /// iCloud GUIDs under any device's prefix, with the PhotoKit adjustment
    /// version their bytes were uploaded from when known.
    func serverChecksums(forICloudGuids guids: [String], ownerId: String) -> [VersionedServerChecksum] {
        serverChecksums(where: DatabaseSchema.iCloudGuid, in: guids, ownerId: ownerId)
    }

    /// Server assets owned by `ownerId` with one of these original filenames,
    /// compared case-insensitively.
    func serverChecksums(forFilenames filenames: [String], ownerId: String) -> [VersionedServerChecksum] {
        serverChecksums(where: "original_filename COLLATE NOCASE", in: filenames, ownerId: ownerId)
    }

    /// Reads a row selected as icloud_id, adjustment_version, asset_type,
    /// checksum, original_filename, updated_at (the server's fileCreatedAt).
    private static func checksumRow(_ statement: OpaquePointer?) -> VersionedServerChecksum? {
        guard let checksum = sqlite3_column_text(statement, 3) else { return nil }
        return VersionedServerChecksum(
            iCloudId: sqlite3_column_text(statement, 0).map { String(cString: $0) },
            adjustmentVersion: sqlite3_column_text(statement, 1).map { String(cString: $0) },
            assetType: sqlite3_column_text(statement, 2).map { String(cString: $0) },
            originalFilename: sqlite3_column_text(statement, 4).map { String(cString: $0) },
            fileCreatedAt: sqlite3_column_text(statement, 5).map { String(cString: $0) },
            checksum: String(cString: checksum)
        )
    }

    private func serverChecksums(where column: String, in values: [String], ownerId: String) -> [VersionedServerChecksum] {
        guard !values.isEmpty else { return [] }
        connection.ensureInitialized()
        var results: [VersionedServerChecksum] = []
        let chunkSize = 500
        for chunkStart in stride(from: 0, to: values.count, by: chunkSize) {
            let chunk = Array(values[chunkStart..<min(chunkStart + chunkSize, values.count)])
            connection.dbQueue.sync { [weak self] in
                guard let self else { return }
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                // updated_at caches the server's fileCreatedAt.
                let sql = """
                SELECT icloud_id, adjustment_version, asset_type, COALESCE(source_checksum, checksum),
                       original_filename, updated_at
                FROM server_assets_cache
                WHERE \(column) IN (\(placeholders)) AND owner_id = ?;
                """
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                    logError("Failed to prepare versioned checksum lookup: \(self.connection.lastErrorMessage)", category: .database)
                    return
                }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                for (index, value) in chunk.enumerated() {
                    sqlite3_bind_text(statement, Int32(index + 1), (value as NSString).utf8String, -1, transient)
                }
                sqlite3_bind_text(statement, Int32(chunk.count + 1), (ownerId as NSString).utf8String, -1, transient)
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let row = Self.checksumRow(statement) { results.append(row) }
                }
            }
        }
        return results
    }
    
    func getServerAssetsCacheCount() -> Int {
        var count = 0
        
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }
            
            let sql = "SELECT COUNT(*) FROM server_assets_cache;"
            var statement: OpaquePointer?
            
            if sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK {
                if sqlite3_step(statement) == SQLITE_ROW {
                    count = Int(sqlite3_column_int(statement, 0))
                }
            }
            sqlite3_finalize(statement)
        }
        
        return count
    }
    
    func hasServerCache() -> Bool {
        var hasCache = false
        
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }
            hasCache = self.hasServerCacheInternal()
        }
        
        return hasCache
    }
    
    /// Internal method for use when already on dbQueue
    func hasServerCacheInternal() -> Bool {
        let sql = "SELECT COUNT(*) FROM server_assets_cache LIMIT 1;"
        var statement: OpaquePointer?
        var hasCache = false
        
        if sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK {
            if sqlite3_step(statement) == SQLITE_ROW {
                hasCache = sqlite3_column_int(statement, 0) > 0
            }
        }
        sqlite3_finalize(statement)
        
        return hasCache
    }
    
    // MARK: - Photos Only on the Server

    /// The account the cache belongs to; nil before the first sync after `login`,
    /// when that can still be the previous account.
    private func cachedAccount(syncedSince login: Date?) -> String? {
        guard let metadata = getSyncMetadata() else { return nil }
        if let login, metadata.lastSyncTime.map({ $0 < login }) ?? true { return nil }
        return metadata.userId
    }

    /// Assets of the synced account's timeline that no photo on this device
    /// stands for, newest first; nil before its first sync, while details of the
    /// assets are missing, and when the database could not be read.
    func serverOnlyAssets(syncedSince login: Date?) -> [RemoteAsset]? {
        guard let ownerId = cachedAccount(syncedSince: login),
              getSyncMetadata()?.hasLivePhotoVideos == true else { return nil }

        // Digests instead of strings: a large library has hundreds of thousands.
        var localHashes = Set<UInt64>()
        guard readInPages("SELECT id, sha1_hash, raw_hash FROM hash_cache WHERE id > ? ORDER BY id LIMIT ?;", row: { row in
            for column in [Int32(1), 2] {
                if let hash = sqlite3_column_text(row, column) { localHashes.insert(StableDigest.of(hash)) }
            }
        }) else { return nil }

        struct Candidate {
            let asset: RemoteAsset
            let cloudItem: UInt64?
            /// Set only for RAW files.
            let rawCaptureTime: UInt64?
        }
        var candidates: [Candidate] = []
        /// iCloud items that are on this device: other versions and the RAW of a
        /// photo are the same item.
        var localCloudItems = Set<UInt64>()
        var photoCaptureTimes = Set<UInt64>()
        let sql = """
            SELECT id, immich_id, checksum, source_checksum, \(DatabaseSchema.iCloudGuid), original_filename,
                   asset_type, updated_at, (julianday(updated_at) - 2440587.5) * 86400.0,
                   width, height, duration_ms, is_favorite, image_version,
                   EXISTS (SELECT 1 FROM uploaded_assets u WHERE u.immich_id = s.immich_id), visibility = 'timeline'
            FROM server_assets_cache s
            WHERE id > ? AND visibility != 'hidden' AND owner_id = ?3
            ORDER BY id LIMIT ?2;
            """
        guard readInPages(sql, ownerId: ownerId, row: { row in
            guard let idText = sqlite3_column_text(row, 1), let captureTime = sqlite3_column_text(row, 7),
                  sqlite3_column_type(row, 8) != SQLITE_NULL else { return }
            let isVideo = sqlite3_column_text(row, 6).map { String(cString: $0) } == "VIDEO"
            let fileExtension = sqlite3_column_text(row, 5)
                .map { (String(cString: $0) as NSString).pathExtension.lowercased() } ?? ""
            let isRAW = HashService.rawIdentifiers.contains(fileExtension)
            // An archived version can be the one this device has.
            let isInTimeline = sqlite3_column_int(row, 15) != 0
            if isInTimeline && !isVideo && !isRAW { photoCaptureTimes.insert(StableDigest.of(captureTime)) }

            let cloudItem = sqlite3_column_text(row, 4).flatMap { $0.pointee == 0 ? nil : StableDigest.of($0) }
            let isOnDevice = sqlite3_column_int(row, 14) != 0 || [Int32(2), 3].contains { column in
                sqlite3_column_text(row, column).map { localHashes.contains(StableDigest.of($0)) } ?? false
            }
            if isOnDevice {
                if let cloudItem { localCloudItems.insert(cloudItem) }
                return
            }
            guard isInTimeline, let id = UUID(uuidString: String(cString: idText)) else { return }
            candidates.append(Candidate(
                asset: RemoteAsset(
                    id: id,
                    // A day number is exact to 0.04 ms, so without rounding a whole
                    // second can end up in the second, or even the minute, before.
                    creationDate: Date(timeIntervalSince1970: (sqlite3_column_double(row, 8) * 1_000).rounded() / 1_000),
                    width: sqlite3_column_int(row, 9),
                    height: sqlite3_column_int(row, 10),
                    durationMilliseconds: sqlite3_column_int(row, 11),
                    isVideo: isVideo,
                    isFavorite: sqlite3_column_int(row, 12) != 0,
                    imageVersion: sqlite3_column_int64(row, 13)
                ),
                cloudItem: cloudItem,
                rawCaptureTime: isRAW ? StableDigest.of(captureTime) : nil
            ))
        }) else { return nil }

        var assets = Array(candidates.lazy.filter { candidate in
            // The camera writes a RAW and its JPEG with one capture time.
            candidate.cloudItem.map { !localCloudItems.contains($0) } ?? true
                && candidate.rawCaptureTime.map { !photoCaptureTimes.contains($0) } ?? true
        }.map(\.asset))
        assets.sort {
            $0.creationDate == $1.creationDate
                ? $0.id.uuidString < $1.id.uuidString : $0.creationDate > $1.creationDate
        }
        return assets
    }

    /// The list last passed to `saveServerOnlyAssets`, in the same order.
    func savedServerOnlyAssets(syncedSince login: Date?) -> [RemoteAsset] {
        guard cachedAccount(syncedSince: login) != nil else { return [] }
        return connection.dbQueue.sync { savedServerOnlyAssetsLocked() }
    }

    /// Keeps the list for the next launch. Most changes concern a few photos, so
    /// only the rows that differ are written.
    func saveServerOnlyAssets(_ assets: [RemoteAsset]) {
        connection.ensureInitialized()
        let savedList = connection.dbQueue.sync { savedServerOnlyAssetsLocked() }
        guard savedList != assets else { return }
        let saved = Set(savedList)
        let changes = saved.subtracting(assets).map { (asset: $0, isRemoved: true) }
            + assets.filter { !saved.contains($0) }.map { (asset: $0, isRemoved: false) }
        let batchSize = 5_000
        for start in stride(from: 0, to: changes.count, by: batchSize) {
            let batch = changes[start..<min(start + batchSize, changes.count)]
            guard connection.dbQueue.sync({ writeServerOnlyAssetsLocked(batch) }) else { return }
        }
    }

    private func savedServerOnlyAssetsLocked() -> [RemoteAsset] {
        let sql = """
            SELECT reference_date, immich_id, width, height, duration_ms, is_video, is_favorite, image_version
            FROM server_only_assets ORDER BY reference_date DESC, immich_id;
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
            logError("Failed to read saved server photos: \(connection.lastErrorMessage)", category: .database)
            return []
        }
        var assets: [RemoteAsset] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = sqlite3_column_blob(statement, 1),
                  Int(sqlite3_column_bytes(statement, 1)) == MemoryLayout<uuid_t>.size else { continue }
            assets.append(RemoteAsset(
                id: UUID(uuid: id.loadUnaligned(as: uuid_t.self)),
                creationDate: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 0)),
                width: sqlite3_column_int(statement, 2),
                height: sqlite3_column_int(statement, 3),
                durationMilliseconds: sqlite3_column_int(statement, 4),
                isVideo: sqlite3_column_int(statement, 5) != 0,
                isFavorite: sqlite3_column_int(statement, 6) != 0,
                imageVersion: sqlite3_column_int64(statement, 7)
            ))
        }
        return assets
    }

    private func writeServerOnlyAssetsLocked(_ changes: ArraySlice<(asset: RemoteAsset, isRemoved: Bool)>) -> Bool {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var insert: OpaquePointer?
        var delete: OpaquePointer?
        defer {
            sqlite3_finalize(insert)
            sqlite3_finalize(delete)
        }
        guard connection.beginTransaction() else {
            logError("Failed to begin saving server photos: \(connection.lastErrorMessage)", category: .database)
            return false
        }
        var succeeded = sqlite3_prepare_v2(
            connection.db, "INSERT OR REPLACE INTO server_only_assets VALUES (?, ?, ?, ?, ?, ?, ?, ?);", -1, &insert, nil
        ) == SQLITE_OK && sqlite3_prepare_v2(
            connection.db, "DELETE FROM server_only_assets WHERE reference_date = ? AND immich_id = ?;", -1, &delete, nil
        ) == SQLITE_OK
        for change in changes where succeeded {
            let asset = change.asset
            let statement = change.isRemoved ? delete : insert
            // The value a Date holds, so that it is read back unchanged.
            sqlite3_bind_double(statement, 1, asset.creationDate.timeIntervalSinceReferenceDate)
            _ = withUnsafeBytes(of: asset.id.uuid) {
                sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), transient)
            }
            if !change.isRemoved {
                sqlite3_bind_int(statement, 3, asset.width)
                sqlite3_bind_int(statement, 4, asset.height)
                sqlite3_bind_int(statement, 5, asset.durationMilliseconds)
                sqlite3_bind_int(statement, 6, asset.isVideo ? 1 : 0)
                sqlite3_bind_int(statement, 7, asset.isFavorite ? 1 : 0)
                sqlite3_bind_int64(statement, 8, asset.imageVersion)
            }
            succeeded = sqlite3_step(statement) == SQLITE_DONE
            sqlite3_reset(statement)
        }
        if succeeded && connection.commitTransaction() { return true }
        logError("Failed to save server photos: \(connection.lastErrorMessage)", category: .database)
        connection.rollbackTransaction()
        return false
    }

    /// Reads a table by ascending id, one page per turn of the database queue, so
    /// the main thread never waits for a whole-table scan. The statement's first
    /// parameter is the last id read and the second the page size.
    private func readInPages(_ sql: String, ownerId: String? = nil, row: (OpaquePointer?) -> Void) -> Bool {
        let pageSize: Int32 = 5_000
        var lastId: Int64 = 0
        connection.ensureInitialized()
        while true {
            let rowCount: Int32? = connection.dbQueue.sync {
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
                sqlite3_bind_int64(statement, 1, lastId)
                sqlite3_bind_int(statement, 2, pageSize)
                if let ownerId {
                    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                    sqlite3_bind_text(statement, 3, ownerId, -1, transient)
                }
                var count: Int32 = 0
                while true {
                    switch sqlite3_step(statement) {
                    case SQLITE_ROW:
                        lastId = sqlite3_column_int64(statement, 0)
                        autoreleasepool { row(statement) }
                        count += 1
                    case SQLITE_DONE:
                        return count
                    default:
                        return nil
                    }
                }
            }
            guard let rowCount else {
                logError("Failed to read server-only photos: \(connection.lastErrorMessage)", category: .database)
                return false
            }
            if rowCount < pageSize { return true }
        }
    }

    // MARK: - Clear Methods
    
    @discardableResult
    func clearServerAssetsCache() -> Bool {
        connection.dbQueue.sync { [weak self] in
            guard let self else { return false }
            logDebug("Clearing server assets cache", category: .database)
            guard self.connection.beginTransaction() else {
                logError("Failed to begin server cache clear: \(self.connection.lastErrorMessage)", category: .database)
                return false
            }

            let statements = [
                // Keeping this index up to date during the full sync that follows
                // rewrites most of it per batch; saveSyncMetadata rebuilds it once.
                "DROP INDEX IF EXISTS idx_server_cache_icloud_guid;",
                "DELETE FROM server_assets_cache;",
                "DELETE FROM server_asset_metadata_pending;",
                "DELETE FROM server_only_assets;",
                "DELETE FROM sync_metadata;",
            ]
            for sql in statements where sqlite3_exec(self.connection.db, sql, nil, nil, nil) != SQLITE_OK {
                logError("Failed to clear server cache: \(self.connection.lastErrorMessage)", category: .database)
                self.connection.rollbackTransaction()
                return false
            }

            guard self.connection.commitTransaction() else {
                logError("Failed to commit server cache clear: \(self.connection.lastErrorMessage)", category: .database)
                self.connection.rollbackTransaction()
                return false
            }
            return true
        }
    }
    
    // MARK: - Sync Metadata

    @discardableResult
    func saveSyncMetadata(
        lastSyncTime: Date,
        syncType: String,
        userId: String,
        serverURL: String,
        totalAssets: Int,
        lastAck: String? = nil,
        hasLivePhotoVideos: Bool = true
    ) -> Bool {
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return false }

            // Before the metadata marks the cache complete: a crash in between
            // then repeats the full sync instead of leaving it unindexed.
            if sqlite3_exec(self.connection.db, DatabaseSchema.createICloudGuidIndex, nil, nil, nil) != SQLITE_OK {
                logWarning("Could not index iCloud GUIDs, lookups will be slow: \(self.connection.lastErrorMessage)", category: .database)
            }

            // Keeps the columns of `saveDetailsReceive`.
            let sql = """
            INSERT INTO sync_metadata
            (id, last_sync_time, last_sync_type, user_id, total_assets, last_ack, server_url, has_live_photo_videos)
            VALUES (1, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                last_sync_time = excluded.last_sync_time, last_sync_type = excluded.last_sync_type,
                user_id = excluded.user_id, total_assets = excluded.total_assets, last_ack = excluded.last_ack,
                server_url = excluded.server_url, has_live_photo_videos = excluded.has_live_photo_videos;
            """

            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                logError("Failed to prepare sync metadata save: \(self.connection.lastErrorMessage)", category: .database)
                return false
            }

            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_double(statement, 1, lastSyncTime.timeIntervalSince1970)
            sqlite3_bind_text(statement, 2, (syncType as NSString).utf8String, -1, transient)
            sqlite3_bind_text(statement, 3, (userId as NSString).utf8String, -1, transient)
            sqlite3_bind_int(statement, 4, Int32(totalAssets))
            if let ack = lastAck {
                sqlite3_bind_text(statement, 5, (ack as NSString).utf8String, -1, transient)
            } else {
                sqlite3_bind_null(statement, 5)
            }
            sqlite3_bind_text(statement, 6, (serverURL as NSString).utf8String, -1, transient)
            sqlite3_bind_int(statement, 7, hasLivePhotoVideos ? 1 : 0)

            if sqlite3_step(statement) != SQLITE_DONE {
                logError("Failed to save sync metadata: \(self.connection.lastErrorMessage)", category: .database)
                sqlite3_finalize(statement)
                return false
            }
            sqlite3_finalize(statement)
            return true
        }
    }

    /// Nil once every asset has its details.
    func saveDetailsReceive(_ receive: AssetDetailsReceive?) -> Bool {
        connection.dbQueue.sync {
            let sql = """
            UPDATE sync_metadata SET has_live_photo_videos = ?1, asset_checkpoint = ?2, details_position = ?3
            WHERE id = 1;
            """
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_bind_int(statement, 1, receive == nil ? 1 : 0) == SQLITE_OK,
                  sqlite3_bind_text(statement, 2, receive?.syncCheckpoint, -1, transient) == SQLITE_OK,
                  sqlite3_bind_text(statement, 3, receive?.position, -1, transient) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else {
                logError("Failed to save the progress of asset details: \(connection.lastErrorMessage)", category: .database)
                return false
            }
            return true
        }
    }

    func getSyncMetadata() -> SyncMetadata? {
        var metadata: SyncMetadata?

        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }

            let sql = """
            SELECT id, last_sync_time, last_sync_type, user_id, total_assets, last_ack, server_url, has_live_photo_videos,
                   asset_checkpoint, details_position
            FROM sync_metadata WHERE id = 1;
            """
            var statement: OpaquePointer?

            if sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK {
                if sqlite3_step(statement) == SQLITE_ROW {
                    let lastSyncTime = sqlite3_column_type(statement, 1) != SQLITE_NULL
                        ? Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))
                        : nil
                    let lastSyncType = sqlite3_column_text(statement, 2).map { String(cString: $0) }
                    let userId = sqlite3_column_text(statement, 3).map { String(cString: $0) }
                    let totalAssets = Int(sqlite3_column_int(statement, 4))
                    let lastAck = sqlite3_column_text(statement, 5).map { String(cString: $0) }
                    let serverURL = sqlite3_column_text(statement, 6).map { String(cString: $0) }

                    metadata = SyncMetadata(
                        lastSyncTime: lastSyncTime,
                        lastSyncType: lastSyncType,
                        userId: userId,
                        serverURL: serverURL,
                        totalAssets: totalAssets,
                        lastAck: lastAck,
                        hasLivePhotoVideos: sqlite3_column_int(statement, 7) != 0,
                        detailsReceive: sqlite3_column_text(statement, 8).map {
                            AssetDetailsReceive(
                                syncCheckpoint: String(cString: $0),
                                position: sqlite3_column_text(statement, 9).map { String(cString: $0) }
                            )
                        }
                    )
                }
            }
            sqlite3_finalize(statement)
        }

        return metadata
    }
}
