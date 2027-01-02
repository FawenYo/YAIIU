import Foundation
import SQLite3

/// Table creation and migrations for the app-group database. Both the app and
/// the background upload extension run this on open, so an upgraded install
/// that only launches the extension still reaches the current schema.
/// Migration steps are append-only.
enum DatabaseSchema {
    static let version = 23

    /// SQL for the iCloud GUID in `icloud_id`: the text after its last colon,
    /// as in `ICloudChecksumReuse.cloudGuid(of:)`. idx_server_cache_icloud_guid
    /// is built on this exact expression; changing it needs a new migration.
    static let iCloudGuid = "replace(icloud_id, rtrim(icloud_id, replace(icloud_id, ':', '')), '')"
    static let createICloudGuidIndex =
        "CREATE INDEX IF NOT EXISTS idx_server_cache_icloud_guid ON server_assets_cache(\(iCloudGuid));"

    typealias Log = (LogLevel, String) -> Void

    /// Returns false when the schema could not be brought to `version`;
    /// the next open retries.
    @discardableResult
    static func prepare(db: OpaquePointer, log: @escaping Log) -> Bool {
        let schema = Migrator(db: db, log: log)
        guard schema.userVersion() < version else { return true }
        // The app and the extension may open the database at the same time.
        // The write lock serializes them; the loser re-reads the version.
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log(.warning, "Database schema preparation deferred: \(schema.lastErrorMessage)")
            return false
        }
        let migrated = schema.migrateLocked()
        guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            log(.error, "Database schema commit failed: \(schema.lastErrorMessage)")
            return false
        }
        return migrated
    }

    private struct Migrator {
        let db: OpaquePointer
        let log: Log

        func migrateLocked() -> Bool {
            let currentVersion = userVersion()
            guard currentVersion < DatabaseSchema.version else { return true }
            createTables()
            log(.info, "Database migration needed: \(currentVersion) -> \(DatabaseSchema.version)")

            if currentVersion < 2 { migrateToV2() }
            if currentVersion < 3 {
                log(.info, "Running v3 remediation by ensuring v2 migration logic is complete")
                migrateToV2()
            }
            if currentVersion < 4 { migrateToV4() }
            if currentVersion < 5 { migrateToV5() }
            if currentVersion < 6 { migrateToV6() }
            if currentVersion < 7 { migrateToV7() }
            if currentVersion < 8 { migrateToV8() }
            if currentVersion < 9 { migrateToV9() }
            if currentVersion < 10 { migrateToV10() }
            if currentVersion < 11 { migrateToV11() }
            if currentVersion < 12 { createLocalPhotoInventoryTables() }
            if currentVersion < 13 { createPendingServerAssetMetadataTable() }
            if currentVersion < 14 { migrateToV14() }
            if currentVersion < 15 { createLivePhotoLinksTable() }
            if currentVersion < 16 { migrateToV16() }
            if currentVersion < 17 { migrateToV17() }
            if currentVersion < 18 { migrateToV18() }
            if currentVersion < 19 { migrateToV19() }
            if currentVersion < 20 { migrateToV20() }
            if currentVersion < 21 { migrateToV21() }
            if currentVersion < 22 { createServerOnlyAssetsTable() }
            if currentVersion < 23 { migrateToV23() }

            guard hasSchemaColumnsForCurrentVersion() else {
                log(.error, "Database migration incomplete; retaining schema version \(currentVersion)")
                return false
            }
            execute("PRAGMA user_version = \(DatabaseSchema.version);")
            log(.info, "Database migration completed to version \(DatabaseSchema.version)")
            return true
        }

        // MARK: - Tables

        private func createTables() {
            execute("""
            CREATE TABLE IF NOT EXISTS uploaded_assets (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                asset_id TEXT NOT NULL,
                resource_type TEXT NOT NULL,
                filename TEXT NOT NULL,
                immich_id TEXT NOT NULL,
                file_size INTEGER,
                is_duplicate INTEGER DEFAULT 0,
                is_favorite INTEGER DEFAULT 0,
                uploaded_at REAL NOT NULL,
                asset_adjustment_version TEXT,
                UNIQUE(asset_id, resource_type)
            );
            """)
            execute("""
            CREATE TABLE IF NOT EXISTS upload_jobs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                asset_id TEXT NOT NULL,
                resource_type TEXT NOT NULL,
                filename TEXT NOT NULL,
                status TEXT DEFAULT 'pending',
                immich_id TEXT,
                error_message TEXT,
                retry_count INTEGER DEFAULT 0,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE(asset_id, resource_type)
            );
            """)
            execute("""
            CREATE TABLE IF NOT EXISTS hash_cache (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                asset_id TEXT NOT NULL UNIQUE,
                sha1_hash TEXT NOT NULL,
                is_on_server INTEGER DEFAULT 0,
                calculated_at REAL NOT NULL,
                checked_at REAL,
                raw_hash TEXT,
                raw_on_server INTEGER DEFAULT 0,
                has_raw INTEGER DEFAULT 0,
                asset_modification_date REAL,
                asset_adjustment_version TEXT
            );
            """)
            execute("""
            CREATE TABLE IF NOT EXISTS server_assets_cache (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                immich_id TEXT NOT NULL UNIQUE,
                checksum TEXT NOT NULL,
                source_checksum TEXT,
                original_filename TEXT,
                asset_type TEXT,
                updated_at TEXT,
                synced_at REAL NOT NULL,
                adjustment_version TEXT
            );
            """)
            execute("""
            CREATE TABLE IF NOT EXISTS sync_metadata (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                last_sync_time REAL,
                last_sync_type TEXT,
                user_id TEXT,
                total_assets INTEGER DEFAULT 0,
                last_ack TEXT,
                server_url TEXT
            );
            """)
            execute("""
            CREATE TABLE IF NOT EXISTS change_tokens (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                token_data BLOB,
                updated_at REAL NOT NULL
            );
            """)
            // Separate foreground cursor: `change_tokens` can be reset or advanced by
            // the extension alone. The two are advanced together only while in lockstep.
            execute("""
            CREATE TABLE IF NOT EXISTS foreground_photo_change_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                token_data BLOB NOT NULL
            );
            """)
            execute("""
            CREATE TABLE IF NOT EXISTS foreground_photo_pending_assets (
                asset_id TEXT PRIMARY KEY NOT NULL
            );
            """)
            createBackgroundUploadTables()
            createLocalPhotoInventoryTables()
            createPendingServerAssetMetadataTable()
            createLivePhotoLinksTable()
            createIndexes()
        }

        private func createBackgroundUploadTables() {
            execute("""
            CREATE TABLE IF NOT EXISTS background_upload_queue (
                asset_id TEXT PRIMARY KEY NOT NULL,
                enqueued_at REAL NOT NULL
            );
            """)
            execute("""
            CREATE TABLE IF NOT EXISTS background_upload_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                bootstrap_token_data BLOB,
                destination_identity TEXT,
                updated_at REAL NOT NULL
            );
            """)
        }

        /// A persistent PhotoKit membership snapshot, independent of hash cache.
        private func createLocalPhotoInventoryTables() {
            execute("""
            CREATE TABLE IF NOT EXISTS local_photo_assets (
                asset_id TEXT PRIMARY KEY NOT NULL,
                is_hidden INTEGER NOT NULL DEFAULT 0
            );
            """)
            execute("""
            CREATE TABLE IF NOT EXISTS local_photo_inventory_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                is_ready INTEGER NOT NULL DEFAULT 0
            );
            """)
        }

        /// Version 13: holds mobile-app metadata whose asset row is not cached yet
        /// (the asset was created after the asset stream was read, or is in the
        /// trash). `ServerAssetRepository.saveServerAssets` merges it when the row
        /// arrives; without it the metadata would be acked and never resent.
        private func createPendingServerAssetMetadataTable() {
            execute("""
            CREATE TABLE IF NOT EXISTS server_asset_metadata_pending (
                immich_id TEXT PRIMARY KEY NOT NULL,
                icloud_id TEXT,
                source_checksum TEXT,
                adjustment_version TEXT
            );
            """)
        }

        /// Live Photos whose still was linked on the server to this paired video.
        private func createLivePhotoLinksTable() {
            // A pre-release build created this table without still_immich_id. Its rows
            // only skip redundant link requests, so dropping them is safe.
            let columns = tableColumns("live_photo_links")
            if !columns.isEmpty && !columns.contains("still_immich_id") {
                execute("DROP TABLE live_photo_links;")
            }
            execute("""
            CREATE TABLE IF NOT EXISTS live_photo_links (
                asset_id TEXT PRIMARY KEY NOT NULL,
                still_immich_id TEXT NOT NULL,
                video_immich_id TEXT NOT NULL,
                linked_at REAL NOT NULL
            );
            """)
        }

        private func createIndexes() {
            execute("CREATE INDEX IF NOT EXISTS idx_jobs_status ON upload_jobs(status)")
            execute("CREATE INDEX IF NOT EXISTS idx_background_upload_queue_enqueued_at ON background_upload_queue(enqueued_at)")
            execute("CREATE INDEX IF NOT EXISTS idx_uploaded_immich_id ON uploaded_assets(immich_id)")
            execute("CREATE INDEX IF NOT EXISTS idx_server_cache_checksum ON server_assets_cache(checksum)")
            execute("CREATE INDEX IF NOT EXISTS idx_hash_on_server ON hash_cache(is_on_server)")
            execute("CREATE INDEX IF NOT EXISTS idx_server_cache_source_checksum ON server_assets_cache(source_checksum)")
        }

        // MARK: - Migrations

        /// Version 2: icloud_id column on server_assets_cache.
        private func migrateToV2() {
            log(.info, "Migrating database to version 2: adding icloud_id column")
            addColumnIfMissing("server_assets_cache", "icloud_id", "TEXT")
        }

        /// Version 4: asset_modification_date column on hash_cache.
        private func migrateToV4() {
            log(.info, "Migrating database to version 4: adding asset_modification_date column")
            addColumnIfMissing("hash_cache", "asset_modification_date", "REAL")
        }

        /// Version 5: last_ack on sync_metadata and owner_id on server_assets_cache.
        private func migrateToV5() {
            log(.info, "Migrating database to version 5")
            addColumnIfMissing("sync_metadata", "last_ack", "TEXT")
            if !tableColumns("server_assets_cache").contains("owner_id") {
                execute("ALTER TABLE server_assets_cache ADD COLUMN owner_id TEXT;")
                execute("CREATE INDEX IF NOT EXISTS idx_server_cache_owner_id ON server_assets_cache(owner_id);")
            }
        }

        private func migrateToV6() {
            guard !tableColumns("sync_metadata").contains("server_url") else { return }
            if sqlite3_exec(db, "ALTER TABLE sync_metadata ADD COLUMN server_url TEXT;", nil, nil, nil) != SQLITE_OK {
                log(.error, "Failed to add server_url column: \(lastErrorMessage)")
            }
        }

        private func migrateToV7() {
            guard !tableColumns("server_assets_cache").contains("source_checksum") else { return }
            if sqlite3_exec(db, "ALTER TABLE server_assets_cache ADD COLUMN source_checksum TEXT;", nil, nil, nil) != SQLITE_OK {
                log(.error, "Failed to add source_checksum column: \(lastErrorMessage)")
            }
        }

        /// Version 8: index source_checksum so album-asset resolution
        /// avoids a full scan of server_assets_cache.
        private func migrateToV8() {
            log(.info, "Migrating database to version 8: indexing source_checksum")
            execute("CREATE INDEX IF NOT EXISTS idx_server_cache_source_checksum ON server_assets_cache(source_checksum)")
        }

        /// Version 9: persist PhotoKit delta candidates so the background upload
        /// extension can advance its persistent change token without losing assets
        /// when a run is interrupted or PhotoKit job capacity is exhausted.
        private func migrateToV9() {
            log(.info, "Migrating database to version 9: adding background upload delta queue")
            createBackgroundUploadTables()
            execute("CREATE INDEX IF NOT EXISTS idx_background_upload_queue_enqueued_at ON background_upload_queue(enqueued_at)")
        }

        /// Version 10: the PhotoKit adjustment version used to distinguish
        /// content changes from metadata-only change events.
        private func migrateToV10() {
            log(.info, "Migrating database to version 10: adding asset_adjustment_version column")
            addColumnIfMissing("hash_cache", "asset_adjustment_version", "TEXT")
        }

        /// Version 11: the adjustment version alongside upload receipts, so a
        /// receipt created after hash-cache invalidation is not mistaken for a
        /// stale receipt.
        private func migrateToV11() {
            log(.info, "Migrating database to version 11: adding uploaded asset adjustment version")
            addColumnIfMissing("uploaded_assets", "asset_adjustment_version", "TEXT")
        }

        /// Version 14: index uploaded_assets.immich_id for server-deletion cleanup,
        /// and drop indexes duplicating UNIQUE-constraint autoindexes.
        private func migrateToV14() {
            log(.info, "Migrating database to version 14: index cleanup")
            execute("CREATE INDEX IF NOT EXISTS idx_uploaded_immich_id ON uploaded_assets(immich_id)")
            execute("DROP INDEX IF EXISTS idx_hash_asset")
            execute("DROP INDEX IF EXISTS idx_server_cache_immich_id")
            execute("DROP INDEX IF EXISTS idx_uploaded_asset")
            execute("DROP INDEX IF EXISTS idx_jobs_asset")
        }

        /// Version 16: remote PhotoKit adjustment version, which lets a fresh
        /// install reuse a server checksum by iCloud ID without rehashing.
        private func migrateToV16() {
            log(.info, "Migrating database to version 16: adding server adjustment version")
            for table in ["server_assets_cache", "server_asset_metadata_pending"] {
                addColumnIfMissing(table, "adjustment_version", "TEXT")
            }
        }

        /// Version 17: mark non-representative burst frames so the Not Uploaded
        /// badge counts only assets the grid can show. Existing rows lack the
        /// flag, so the inventory is re-seeded on the next foreground run.
        private func migrateToV17() {
            log(.info, "Migrating database to version 17: adding inventory burst frame flag")
            addColumnIfMissing("local_photo_assets", "is_burst_frame", "INTEGER NOT NULL DEFAULT 0")
            execute("UPDATE local_photo_inventory_state SET is_ready = 0 WHERE id = 1;")
        }

        /// Version 18: photos whose Immich copy was deleted before the app had
        /// synced it stayed marked as uploaded, and the delete event is not sent
        /// again. Recheck every mark that neither an upload receipt nor a cached
        /// server asset explains.
        private func migrateToV18() {
            log(.info, "Migrating database to version 18: rechecking unexplained uploaded marks")
            execute("""
            WITH server_hashes(hash) AS (SELECT COALESCE(source_checksum, checksum) FROM server_assets_cache)
            UPDATE hash_cache SET checked_at = NULL
            WHERE (is_on_server = 1 AND sha1_hash NOT IN server_hashes AND NOT EXISTS (
                    SELECT 1 FROM uploaded_assets u
                    WHERE u.asset_id = hash_cache.asset_id AND u.resource_type != 'raw'))
               OR (raw_on_server = 1 AND raw_hash NOT IN server_hashes AND NOT EXISTS (
                    SELECT 1 FROM uploaded_assets u
                    WHERE u.asset_id = hash_cache.asset_id AND u.resource_type = 'raw'));
            """)
        }

        /// Version 19: find server assets by iCloud GUID. Fresh installs never
        /// got idx_server_cache_icloud_id, whose column did not exist yet when
        /// it was created, and SQLite preferred the owner index, which matches
        /// nearly every row, so each lookup walked the whole table.
        private func migrateToV19() {
            log(.info, "Migrating database to version 19: indexing server assets by iCloud GUID")
            execute("DROP INDEX IF EXISTS idx_server_cache_owner_id")
            execute("DROP INDEX IF EXISTS idx_server_cache_icloud_id")
            execute(DatabaseSchema.createICloudGuidIndex)
        }

        /// Version 20: whether a Live Photo's video reached the server. Assets
        /// cached before this version do not say, so has_live_photo_videos stays
        /// 0 until the next sync has received every asset again.
        private func migrateToV20() {
            log(.info, "Migrating database to version 20: tracking Live Photo videos on the server")
            addColumnIfMissing("server_assets_cache", "live_photo_video_id", "TEXT")
            addColumnIfMissing("sync_metadata", "has_live_photo_videos", "INTEGER NOT NULL DEFAULT 0")
            addColumnIfMissing("hash_cache", "live_video_missing", "INTEGER NOT NULL DEFAULT 0")
        }

        /// Version 21: what the grid needs to show a photo that is only on the
        /// server. Clearing has_live_photo_videos makes the next sync receive
        /// every asset again, which fills the new columns.
        private func migrateToV21() {
            log(.info, "Migrating database to version 21: describing server assets for the photo grid")
            addColumnIfMissing("server_assets_cache", "visibility", "TEXT")
            addColumnIfMissing("server_assets_cache", "is_favorite", "INTEGER")
            addColumnIfMissing("server_assets_cache", "width", "INTEGER")
            addColumnIfMissing("server_assets_cache", "height", "INTEGER")
            addColumnIfMissing("server_assets_cache", "duration_ms", "INTEGER")
            addColumnIfMissing("server_assets_cache", "image_version", "INTEGER")
            execute("UPDATE sync_metadata SET has_live_photo_videos = 0;")
        }

        /// Version 22: the server photos the grid last showed, so the next launch
        /// shows them without waiting for a sync. Stored in display order.
        private func createServerOnlyAssetsTable() {
            log(.info, "Migrating database to version 22: remembering the server photos of the grid")
            execute("""
            CREATE TABLE IF NOT EXISTS server_only_assets (
                reference_date REAL NOT NULL,
                immich_id BLOB NOT NULL,
                width INTEGER NOT NULL,
                height INTEGER NOT NULL,
                duration_ms INTEGER NOT NULL,
                is_video INTEGER NOT NULL,
                is_favorite INTEGER NOT NULL,
                image_version INTEGER NOT NULL,
                PRIMARY KEY (reference_date DESC, immich_id)
            ) WITHOUT ROWID;
            """)
        }

        /// Version 23: progress of receiving every asset again while
        /// has_live_photo_videos is 0. See `AssetDetailsReceive`.
        private func migrateToV23() {
            log(.info, "Migrating database to version 23: tracking how many server assets have their details")
            addColumnIfMissing("sync_metadata", "asset_checkpoint", "TEXT")
            addColumnIfMissing("sync_metadata", "details_position", "TEXT")
        }

        private func hasSchemaColumnsForCurrentVersion() -> Bool {
            ["last_ack", "server_url", "has_live_photo_videos", "asset_checkpoint", "details_position"]
                .allSatisfy(tableColumns("sync_metadata").contains)
                && ["source_checksum", "adjustment_version", "live_photo_video_id", "visibility", "is_favorite",
                    "width", "height", "duration_ms", "image_version"]
                    .allSatisfy(tableColumns("server_assets_cache").contains)
                && ["asset_adjustment_version", "live_video_missing"].allSatisfy(tableColumns("hash_cache").contains)
                && tableColumns("uploaded_assets").contains("asset_adjustment_version")
                && ["asset_id", "is_hidden", "is_burst_frame"].allSatisfy(tableColumns("local_photo_assets").contains)
                && ["id", "is_ready"].allSatisfy(tableColumns("local_photo_inventory_state").contains)
                && ["immich_id", "icloud_id", "source_checksum", "adjustment_version"]
                    .allSatisfy(tableColumns("server_asset_metadata_pending").contains)
                && ["asset_id", "enqueued_at"].allSatisfy(tableColumns("background_upload_queue").contains)
                && ["bootstrap_token_data", "destination_identity", "updated_at"]
                    .allSatisfy(tableColumns("background_upload_state").contains)
                && ["asset_id", "still_immich_id", "video_immich_id"].allSatisfy(tableColumns("live_photo_links").contains)
                && ["reference_date", "immich_id", "image_version"].allSatisfy(tableColumns("server_only_assets").contains)
        }

        // MARK: - Helpers

        func userVersion() -> Int {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int(statement, 0))
        }

        private func addColumnIfMissing(_ table: String, _ column: String, _ type: String) {
            guard !tableColumns(table).contains(column) else { return }
            execute("ALTER TABLE \(table) ADD COLUMN \(column) \(type);")
        }

        private func tableColumns(_ table: String) -> Set<String> {
            var found = Set<String>()
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &statement, nil) == SQLITE_OK else {
                return found
            }
            while sqlite3_step(statement) == SQLITE_ROW {
                if let name = sqlite3_column_text(statement, 1) {
                    found.insert(String(cString: name))
                }
            }
            return found
        }

        private func execute(_ sql: String) {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
                sqlite3_step(statement)
            }
        }

        var lastErrorMessage: String {
            String(cString: sqlite3_errmsg(db))
        }
    }
}
