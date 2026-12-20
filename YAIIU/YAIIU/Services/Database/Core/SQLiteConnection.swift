import Foundation
import SQLite3

final class SQLiteConnection {
    static let shared = SQLiteConnection()
    
    private(set) var db: OpaquePointer?
    let dbQueue = DispatchQueue(label: "com.fawenyo.yaiiu.database", qos: .userInitiated)
    
    private let dbName = "yaiiu.sqlite"
    private var isInitialized = false
    private let initLock = NSLock()
    
    private static let schemaVersion = 17
    
    private init(databasePath: String? = nil) {
        dbQueue.async { [weak self] in
            guard let self else { return }
            if let databasePath {
                self.openDatabaseAtPath(databasePath)
            } else {
                self.openDatabase()
            }
            self.createTables()
            self.migrateIfNeeded()
            self.initLock.lock()
            self.isInitialized = true
            self.initLock.unlock()
            logDebug("SQLiteConnection initialized", category: .database)
        }
    }

#if DEBUG
    static func testing(databasePath: String) -> SQLiteConnection {
        SQLiteConnection(databasePath: databasePath)
    }
#endif
    
    deinit {
        sqlite3_close(db)
    }
    
    // MARK: - Initialization
    
    func ensureInitialized() {
        initLock.lock()
        let initialized = isInitialized
        initLock.unlock()
        
        if !initialized {
            dbQueue.sync { }
        }
    }
    
    // MARK: - Database Setup
    
    private func openDatabase() {
        let appGroupIdentifier = "group.com.fawenyo.yaiiu"
        
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) else {
            logError("Failed to get app group container URL", category: .database)
            let fileURL = documentsDirectory.appendingPathComponent(dbName)
            openDatabaseAtPath(fileURL.path)
            return
        }
        
        let fileURL = containerURL.appendingPathComponent(dbName)
        logDebug("Opening database at: \(fileURL.path)", category: .database)
        openDatabaseAtPath(fileURL.path)
    }
    
    private func openDatabaseAtPath(_ path: String) {
        if sqlite3_open(path, &db) != SQLITE_OK {
            let errorMsg = String(cString: sqlite3_errmsg(db))
            logError("Failed to open database: \(errorMsg)", category: .database)
            return
        }
        
        logDebug("Database opened successfully", category: .database)
        enableWALMode()
        sqlite3_busy_timeout(db, 5000)
    }
    
    private func enableWALMode() {
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA journal_mode=WAL;", -1, &statement, nil) == SQLITE_OK {
            sqlite3_step(statement)
        }
        sqlite3_finalize(statement)
    }
    
    private var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    
    // MARK: - Schema Management
    
    private func createTables() {
        createUploadedAssetsTable()
        createUploadJobsTable()
        createHashCacheTable()
        createServerAssetsCacheTable()
        createSyncMetadataTable()
        createChangeTokensTable()
        createForegroundPhotoStateTables()
        createBackgroundUploadQueueTable()
        createBackgroundUploadStateTable()
        createLocalPhotoInventoryTables()
        createPendingServerAssetMetadataTable()
        createLivePhotoLinksTable()
        createIndexes()
    }
    
    private func createUploadedAssetsTable() {
        let sql = """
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
        """
        executeStatement(sql)
    }
    
    private func createUploadJobsTable() {
        let sql = """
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
        """
        executeStatement(sql)
    }
    
    private func createHashCacheTable() {
        let sql = """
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
        """
        executeStatement(sql)
    }
    
    private func createServerAssetsCacheTable() {
        let sql = """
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
        """
        executeStatement(sql)
    }
    
    private func createSyncMetadataTable() {
        let sql = """
        CREATE TABLE IF NOT EXISTS sync_metadata (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            last_sync_time REAL,
            last_sync_type TEXT,
            user_id TEXT,
            total_assets INTEGER DEFAULT 0,
            last_ack TEXT,
            server_url TEXT
        );
        """
        executeStatement(sql)
    }
    
    private func createChangeTokensTable() {
        let sql = """
        CREATE TABLE IF NOT EXISTS change_tokens (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            token_data BLOB,
            updated_at REAL NOT NULL
        );
        """
        executeStatement(sql)
    }

    /// Separate foreground cursor: `change_tokens` can be reset or advanced by the
    /// extension alone. The two are advanced together only while in lockstep.
    private func createForegroundPhotoStateTables() {
        executeStatement("""
            CREATE TABLE IF NOT EXISTS foreground_photo_change_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                token_data BLOB NOT NULL
            );
        """)
        executeStatement("""
            CREATE TABLE IF NOT EXISTS foreground_photo_pending_assets (
                asset_id TEXT PRIMARY KEY NOT NULL
            );
        """)
    }

    private func createBackgroundUploadQueueTable() {
        let sql = """
        CREATE TABLE IF NOT EXISTS background_upload_queue (
            asset_id TEXT PRIMARY KEY NOT NULL,
            enqueued_at REAL NOT NULL
        );
        """
        executeStatement(sql)
    }

    private func createBackgroundUploadStateTable() {
        let sql = """
        CREATE TABLE IF NOT EXISTS background_upload_state (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            bootstrap_token_data BLOB,
            destination_identity TEXT,
            updated_at REAL NOT NULL
        );
        """
        executeStatement(sql)
    }
    
    /// A persistent PhotoKit membership snapshot, independent of hash cache.
    /// Version 13: holds mobile-app metadata whose asset row is not cached yet
    /// (the asset was created after the asset stream was read, or is in the
    /// trash). `ServerAssetRepository.saveServerAssets` merges it when the row
    /// arrives; without it the metadata would be acked and never resent.
    private func createPendingServerAssetMetadataTable() {
        executeStatement("""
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
            executeStatement("DROP TABLE live_photo_links;")
        }
        executeStatement("""
        CREATE TABLE IF NOT EXISTS live_photo_links (
            asset_id TEXT PRIMARY KEY NOT NULL,
            still_immich_id TEXT NOT NULL,
            video_immich_id TEXT NOT NULL,
            linked_at REAL NOT NULL
        );
        """)
    }

    private func createLocalPhotoInventoryTables() {
        executeStatement("""
            CREATE TABLE IF NOT EXISTS local_photo_assets (
                asset_id TEXT PRIMARY KEY NOT NULL,
                is_hidden INTEGER NOT NULL DEFAULT 0
            );
            """)
        executeStatement("""
            CREATE TABLE IF NOT EXISTS local_photo_inventory_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                is_ready INTEGER NOT NULL DEFAULT 0
            );
            """)
    }

    private func createIndexes() {
        executeStatement("CREATE INDEX IF NOT EXISTS idx_jobs_status ON upload_jobs(status)")
        executeStatement("CREATE INDEX IF NOT EXISTS idx_background_upload_queue_enqueued_at ON background_upload_queue(enqueued_at)")
        executeStatement("CREATE INDEX IF NOT EXISTS idx_uploaded_immich_id ON uploaded_assets(immich_id)")
        executeStatement("CREATE INDEX IF NOT EXISTS idx_server_cache_checksum ON server_assets_cache(checksum)")
        executeStatement("CREATE INDEX IF NOT EXISTS idx_server_cache_icloud_id ON server_assets_cache(icloud_id)")
        executeStatement("CREATE INDEX IF NOT EXISTS idx_hash_on_server ON hash_cache(is_on_server)")
        executeStatement("CREATE INDEX IF NOT EXISTS idx_server_cache_source_checksum ON server_assets_cache(source_checksum)")
    }
    
    // MARK: - Schema Migration
    
    private func getCurrentSchemaVersion() -> Int {
        var version = 0
        let sql = "PRAGMA user_version;"
        var statement: OpaquePointer?
        
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            if sqlite3_step(statement) == SQLITE_ROW {
                version = Int(sqlite3_column_int(statement, 0))
            }
        }
        sqlite3_finalize(statement)
        return version
    }
    
    private func setSchemaVersion(_ version: Int) {
        let sql = "PRAGMA user_version = \(version);"
        executeStatement(sql)
    }
    
    /// Perform database migrations if needed.
    /// Tables are always created first via `createTables()`, so migrations
    /// can safely use ALTER TABLE even on a fresh install.
    private func migrateIfNeeded() {
        let currentVersion = getCurrentSchemaVersion()
        
        if currentVersion < SQLiteConnection.schemaVersion {
            logInfo("Database migration needed: \(currentVersion) -> \(SQLiteConnection.schemaVersion)", category: .database)

            if currentVersion < 2 { migrateToV2() }
            if currentVersion < 3 {
                logInfo("Running v3 remediation by ensuring v2 migration logic is complete", category: .database)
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

            guard hasSchemaColumnsForCurrentVersion() else {
                logError("Database migration incomplete; retaining schema version \(currentVersion)", category: .database)
                return
            }
            setSchemaVersion(SQLiteConnection.schemaVersion)
            logInfo("Database migration completed to version \(SQLiteConnection.schemaVersion)", category: .database)
        }
    }
    
    /// Migration to version 2: Add icloud_id column to server_assets_cache table.
    private func migrateToV2() {
        logInfo("Migrating database to version 2: adding icloud_id column", category: .database)
        
        // Check if column already exists (in case of partial migration)
        let checkSql = "PRAGMA table_info(server_assets_cache);"
        var statement: OpaquePointer?
        var hasICloudIdColumn = false
        
        if sqlite3_prepare_v2(db, checkSql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let columnName = sqlite3_column_text(statement, 1) {
                    let name = String(cString: columnName)
                    if name == "icloud_id" {
                        hasICloudIdColumn = true
                        break
                    }
                }
            }
        }
        sqlite3_finalize(statement)
        
        if !hasICloudIdColumn {
            executeStatement("ALTER TABLE server_assets_cache ADD COLUMN icloud_id TEXT;")
            logDebug("Added icloud_id column to server_assets_cache", category: .database)
        } else {
            logDebug("icloud_id column already exists, skipping", category: .database)
        }
    }

    /// Migration to version 4: Add asset_modification_date column to hash_cache table.
    private func migrateToV4() {
        logInfo("Migrating database to version 4: adding asset_modification_date column", category: .database)

        let checkSql = "PRAGMA table_info(hash_cache);"
        var statement: OpaquePointer?
        var hasColumn = false

        if sqlite3_prepare_v2(db, checkSql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let columnName = sqlite3_column_text(statement, 1) {
                    if String(cString: columnName) == "asset_modification_date" {
                        hasColumn = true
                        break
                    }
                }
            }
        }
        sqlite3_finalize(statement)

        if !hasColumn {
            executeStatement("ALTER TABLE hash_cache ADD COLUMN asset_modification_date REAL;")
            logDebug("Added asset_modification_date column to hash_cache", category: .database)
        } else {
            logDebug("asset_modification_date column already exists, skipping", category: .database)
        }
    }

    /// Migration to version 5: Add last_ack column to sync_metadata table and owner_id column to server_assets_cache table.
    private func migrateToV5() {
        logInfo("Migrating database to version 5", category: .database)

        let syncCheckSql = "PRAGMA table_info(sync_metadata);"
        var statement: OpaquePointer?
        var hasLastAck = false

        if sqlite3_prepare_v2(db, syncCheckSql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let columnName = sqlite3_column_text(statement, 1) {
                    if String(cString: columnName) == "last_ack" {
                        hasLastAck = true
                        break
                    }
                }
            }
        }
        sqlite3_finalize(statement)

        if !hasLastAck {
            executeStatement("ALTER TABLE sync_metadata ADD COLUMN last_ack TEXT;")
            logDebug("Added last_ack column to sync_metadata", category: .database)
        }

        let assetCheckSql = "PRAGMA table_info(server_assets_cache);"
        var hasOwnerId = false

        if sqlite3_prepare_v2(db, assetCheckSql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let columnName = sqlite3_column_text(statement, 1) {
                    if String(cString: columnName) == "owner_id" {
                        hasOwnerId = true
                        break
                    }
                }
            }
        }
        sqlite3_finalize(statement)

        if !hasOwnerId {
            executeStatement("ALTER TABLE server_assets_cache ADD COLUMN owner_id TEXT;")
            executeStatement("CREATE INDEX IF NOT EXISTS idx_server_cache_owner_id ON server_assets_cache(owner_id);")
            logDebug("Added owner_id column to server_assets_cache", category: .database)
        }
    }

    private func migrateToV6() {
        let checkSql = "PRAGMA table_info(sync_metadata);"
        var statement: OpaquePointer?
        var hasServerURL = false

        if sqlite3_prepare_v2(db, checkSql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let columnName = sqlite3_column_text(statement, 1),
                   String(cString: columnName) == "server_url" {
                    hasServerURL = true
                    break
                }
            }
        }
        sqlite3_finalize(statement)

        if !hasServerURL {
            guard sqlite3_exec(db, "ALTER TABLE sync_metadata ADD COLUMN server_url TEXT;", nil, nil, nil) == SQLITE_OK else {
                logError("Failed to add server_url column: \(lastErrorMessage)", category: .database)
                return
            }
        }
    }
    private func migrateToV7() {
        let checkSql = "PRAGMA table_info(server_assets_cache);"
        var statement: OpaquePointer?
        var hasSourceChecksum = false

        if sqlite3_prepare_v2(db, checkSql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let columnName = sqlite3_column_text(statement, 1),
                   String(cString: columnName) == "source_checksum" {
                    hasSourceChecksum = true
                    break
                }
            }
        }
        sqlite3_finalize(statement)

        if !hasSourceChecksum {
            guard sqlite3_exec(db, "ALTER TABLE server_assets_cache ADD COLUMN source_checksum TEXT;", nil, nil, nil) == SQLITE_OK else {
                logError("Failed to add source_checksum column: \(lastErrorMessage)", category: .database)
                return
            }
        }
    }

    /// Migration to version 8: index source_checksum so album-asset resolution
    /// avoids a full scan of server_assets_cache.
    private func migrateToV8() {
        logInfo("Migrating database to version 8: indexing source_checksum", category: .database)
        executeStatement("CREATE INDEX IF NOT EXISTS idx_server_cache_source_checksum ON server_assets_cache(source_checksum)")
    }

    /// Migration to version 9: persist PhotoKit delta candidates so the background
    /// upload extension can advance its persistent change token without losing assets
    /// when a run is interrupted or PhotoKit job capacity is exhausted.
    private func migrateToV9() {
        logInfo("Migrating database to version 9: adding background upload delta queue", category: .database)
        executeStatement("""
            CREATE TABLE IF NOT EXISTS background_upload_queue (
                asset_id TEXT PRIMARY KEY NOT NULL,
                enqueued_at REAL NOT NULL
            );
        """)
        executeStatement(
            "CREATE INDEX IF NOT EXISTS idx_background_upload_queue_enqueued_at ON background_upload_queue(enqueued_at)"
        )
        executeStatement("""
            CREATE TABLE IF NOT EXISTS background_upload_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                bootstrap_token_data BLOB,
                destination_identity TEXT,
                updated_at REAL NOT NULL
            );
        """)
    }

    /// Migration to version 10: persist the PhotoKit adjustment version
    /// used to distinguish content changes from metadata-only change events.
    private func migrateToV10() {
        logInfo("Migrating database to version 10: adding asset_adjustment_version column", category: .database)
        guard !tableColumns("hash_cache").contains("asset_adjustment_version") else {
            logDebug("asset_adjustment_version column already exists, skipping", category: .database)
            return
        }
        executeStatement("ALTER TABLE hash_cache ADD COLUMN asset_adjustment_version TEXT;")
    }

    /// Migration to version 11: persist the adjustment version alongside upload
    /// receipts so a receipt created after hash-cache invalidation is not
    /// mistaken for a stale receipt.
    private func migrateToV11() {
        logInfo("Migrating database to version 11: adding uploaded asset adjustment version", category: .database)
        guard !tableColumns("uploaded_assets").contains("asset_adjustment_version") else {
            logDebug("uploaded asset adjustment version column already exists, skipping", category: .database)
            return
        }
        executeStatement("ALTER TABLE uploaded_assets ADD COLUMN asset_adjustment_version TEXT;")
    }

    /// Migration to version 14: index uploaded_assets.immich_id for server-deletion
    /// cleanup, and drop indexes duplicating UNIQUE-constraint autoindexes.
    private func migrateToV14() {
        logInfo("Migrating database to version 14: index cleanup", category: .database)
        executeStatement("CREATE INDEX IF NOT EXISTS idx_uploaded_immich_id ON uploaded_assets(immich_id)")
        executeStatement("DROP INDEX IF EXISTS idx_hash_asset")
        executeStatement("DROP INDEX IF EXISTS idx_server_cache_immich_id")
        executeStatement("DROP INDEX IF EXISTS idx_uploaded_asset")
        executeStatement("DROP INDEX IF EXISTS idx_jobs_asset")
    }

    /// Migration to version 16: remote PhotoKit adjustment version, which lets
    /// a fresh install reuse a server checksum by iCloud ID without rehashing.
    private func migrateToV16() {
        logInfo("Migrating database to version 16: adding server adjustment version", category: .database)
        for table in ["server_assets_cache", "server_asset_metadata_pending"]
        where !tableColumns(table).contains("adjustment_version") {
            executeStatement("ALTER TABLE \(table) ADD COLUMN adjustment_version TEXT;")
        }
    }


    /// Migration to version 17: mark non-representative burst frames so the
    /// Not Uploaded badge counts only assets the grid can show. Existing rows
    /// lack the flag, so the inventory is re-seeded on the next foreground run.
    private func migrateToV17() {
        logInfo("Migrating database to version 17: adding inventory burst frame flag", category: .database)
        if !tableColumns("local_photo_assets").contains("is_burst_frame") {
            executeStatement("ALTER TABLE local_photo_assets ADD COLUMN is_burst_frame INTEGER NOT NULL DEFAULT 0;")
        }
        executeStatement("UPDATE local_photo_inventory_state SET is_ready = 0 WHERE id = 1;")
    }

    private func hasSchemaColumnsForCurrentVersion() -> Bool {
        let syncMetadataColumns = tableColumns("sync_metadata")
        let serverAssetColumns = tableColumns("server_assets_cache")
        let backgroundUploadQueueColumns = tableColumns("background_upload_queue")
        let backgroundUploadStateColumns = tableColumns("background_upload_state")
        let hashCacheColumns = tableColumns("hash_cache")
        let uploadedAssetColumns = tableColumns("uploaded_assets")
        let inventoryColumns = tableColumns("local_photo_assets")
        let inventoryStateColumns = tableColumns("local_photo_inventory_state")
        let pendingMetadataColumns = tableColumns("server_asset_metadata_pending")
        return ["last_ack", "server_url"].allSatisfy(syncMetadataColumns.contains)
            && ["source_checksum", "adjustment_version"].allSatisfy(serverAssetColumns.contains)
            && hashCacheColumns.contains("asset_adjustment_version")
            && uploadedAssetColumns.contains("asset_adjustment_version")
            && ["asset_id", "is_hidden", "is_burst_frame"].allSatisfy(inventoryColumns.contains)
            && ["id", "is_ready"].allSatisfy(inventoryStateColumns.contains)
            && ["immich_id", "icloud_id", "source_checksum", "adjustment_version"].allSatisfy(pendingMetadataColumns.contains)
            && ["asset_id", "enqueued_at"].allSatisfy(backgroundUploadQueueColumns.contains)
            && ["bootstrap_token_data", "destination_identity", "updated_at"].allSatisfy(backgroundUploadStateColumns.contains)
            && ["asset_id", "still_immich_id", "video_immich_id"].allSatisfy(tableColumns("live_photo_links").contains)
    }

    private func tableColumns(_ table: String) -> Set<String> {
        var found = Set<String>()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &statement, nil) == SQLITE_OK else {
            return found
        }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1) {
                found.insert(String(cString: name))
            }
        }
        sqlite3_finalize(statement)
        return found
    }

    // MARK: - Statement Execution
    
    func executeStatement(_ sql: String) {
        var statement: OpaquePointer?
        
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            sqlite3_step(statement)
        }
        
        sqlite3_finalize(statement)
    }
    
    func prepareStatement(_ sql: String) -> OpaquePointer? {
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            return statement
        }
        return nil
    }
    
    // MARK: - Transaction Management
    
    @discardableResult
    func beginTransaction() -> Bool {
        sqlite3_exec(db, "BEGIN TRANSACTION;", nil, nil, nil) == SQLITE_OK
    }

    /// Takes the write lock up front, so a read inside the transaction cannot be
    /// invalidated by another process before this transaction writes.
    @discardableResult
    func beginImmediateTransaction() -> Bool {
        sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK
    }

    @discardableResult
    func commitTransaction() -> Bool {
        sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK
    }

    @discardableResult
    func rollbackTransaction() -> Bool {
        sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) == SQLITE_OK
    }

    @discardableResult
    func inTransaction(_ block: () -> Void) -> Bool {
        guard beginTransaction() else { return false }
        block()
        guard commitTransaction() else {
            rollbackTransaction()
            return false
        }
        return true
    }

    /// Flush WAL journal to the main database file so a file copy is complete.
    func checkpointWAL() {
        sqlite3_exec(db, "PRAGMA wal_checkpoint(FULL);", nil, nil, nil)
    }

    // MARK: - Error Handling
    
    var lastErrorMessage: String {
        String(cString: sqlite3_errmsg(db))
    }
}
