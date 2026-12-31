import Foundation
import Photos
import SQLite3


struct CloudMetadataCandidate {
    let assetId: String
    let immichId: String
    let serverICloudId: String?
    let sourceChecksum: String?
    let serverAdjustmentVersion: String?
    /// Local hash version, present only when the local primary hash equals
    /// this server asset's bytes; it then proves the version they came from.
    let verifiedAdjustmentVersion: String?

    /// The server lacks a PhotoKit tuple this device can prove, so its
    /// checksum cannot yet be reused by iCloud ID after a reinstall.
    var needsAdjustmentTimePublish: Bool {
        PhotoAssetAdjustmentVersion.needsPublish(proven: verifiedAdjustmentVersion, published: serverAdjustmentVersion)
    }
}

final class HashCacheRepository {
    private let connection: SQLiteConnection
    
    init(connection: SQLiteConnection = .shared) {
        self.connection = connection
    }
    
    // MARK: - Save Methods
    
    func saveHashCache(localIdentifier: String, sha1Hash: String) {
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }
            self.saveHashCacheInternal(
                localIdentifier: localIdentifier,
                sha1Hash: sha1Hash,
                rawHash: nil,
                hasRAW: false,
                modificationDate: nil,
                adjustmentVersion: nil
            )
        }
    }

    func saveMultiResourceHashCache(
        localIdentifier: String,
        primaryHash: String,
        rawHash: String?,
        hasRAW: Bool,
        modificationDate: Date? = nil,
        adjustmentVersion: String? = nil
    ) {
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }
            self.saveHashCacheInternal(
                localIdentifier: localIdentifier,
                sha1Hash: primaryHash,
                rawHash: rawHash,
                hasRAW: hasRAW,
                modificationDate: modificationDate,
                adjustmentVersion: adjustmentVersion
            )
        }
    }

    typealias MultiResourceHashEntry = (
        localIdentifier: String,
        primaryHash: String,
        rawHash: String?,
        modificationDate: Date?,
        adjustmentVersion: String?
    )

    /// Records hashes copied from server assets as already checked; the caller
    /// must hold ServerAssetVerificationGate across the cache read that
    /// produced them and this write. One commit for the whole batch: per-row
    /// commits cost an fsync each, which dominates for a large library.
    func saveServerVerifiedHashes(_ entries: [MultiResourceHashEntry]) {
        guard !entries.isEmpty else { return }
        let checkedAt = Date().timeIntervalSince1970
        connection.dbQueue.sync {
            let inTransaction = connection.beginTransaction()
            for entry in entries {
                saveHashCacheInternal(
                    localIdentifier: entry.localIdentifier,
                    sha1Hash: entry.primaryHash,
                    rawHash: entry.rawHash,
                    hasRAW: entry.rawHash != nil,
                    modificationDate: entry.modificationDate,
                    adjustmentVersion: entry.adjustmentVersion,
                    checkedAt: checkedAt,
                    ownsTransaction: !inTransaction
                )
            }
            if inTransaction && !connection.commitTransaction() {
                logError(
                    "Hash cache batch commit failed: count=\(entries.count), error=\(String(cString: sqlite3_errmsg(connection.db)))",
                    category: .database
                )
                connection.rollbackTransaction()
            }
        }
    }

    private func saveHashCacheInternal(
        localIdentifier: String,
        sha1Hash: String,
        rawHash: String?,
        hasRAW: Bool,
        modificationDate: Date?,
        adjustmentVersion: String?,
        checkedAt: TimeInterval? = nil,
        ownsTransaction: Bool = true
    ) {
        let sql = """
        INSERT OR REPLACE INTO hash_cache
        (asset_id, sha1_hash, is_on_server, calculated_at, raw_hash, raw_on_server, has_raw, asset_modification_date, asset_adjustment_version, checked_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """

        // One commit for the hash write and pending cleanup instead of two fsyncs.
        let inTransaction = ownsTransaction && adjustmentVersion != nil && connection.beginTransaction()
        var statement: OpaquePointer?

        if sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, (localIdentifier as NSString).utf8String, -1, nil)
            sqlite3_bind_text(statement, 2, (sha1Hash as NSString).utf8String, -1, nil)
            sqlite3_bind_int(statement, 3, checkedAt != nil ? 1 : 0)
            sqlite3_bind_double(statement, 4, Date().timeIntervalSince1970)

            if let rawHash = rawHash {
                sqlite3_bind_text(statement, 5, (rawHash as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(statement, 5)
            }

            sqlite3_bind_int(statement, 6, checkedAt != nil && hasRAW ? 1 : 0)
            sqlite3_bind_int(statement, 7, hasRAW ? 1 : 0)

            if let modDate = modificationDate {
                sqlite3_bind_double(statement, 8, modDate.timeIntervalSince1970)
            } else {
                sqlite3_bind_null(statement, 8)
            }

            if let adjustmentVersion {
                sqlite3_bind_text(statement, 9, (adjustmentVersion as NSString).utf8String, -1, nil)
            } else {
                sqlite3_bind_null(statement, 9)
            }

            if let checkedAt {
                sqlite3_bind_double(statement, 10, checkedAt)
            } else {
                sqlite3_bind_null(statement, 10)
            }

            let hashSaved = sqlite3_step(statement) == SQLITE_DONE
            if !hashSaved {
                logError(
                    "Hash cache write failed: asset=\(localIdentifier), error=\(String(cString: sqlite3_errmsg(connection.db)))",
                    category: .database
                )
            } else if adjustmentVersion != nil {
                // A versioned hash was computed from the current
                // PhotoKit resources. It resolves the durable retry created by
                // a prior PhotoKit change; hashes without version evidence do
                // not resolve pending work.
                var pendingStatement: OpaquePointer?
                if sqlite3_prepare_v2(
                    connection.db,
                    "DELETE FROM foreground_photo_pending_assets WHERE asset_id = ?;",
                    -1,
                    &pendingStatement,
                    nil
                ) == SQLITE_OK {
                    sqlite3_bind_text(
                        pendingStatement,
                        1,
                        (localIdentifier as NSString).utf8String,
                        -1,
                        nil
                    )
                    if sqlite3_step(pendingStatement) != SQLITE_DONE {
                        logError(
                            "Foreground pending asset cleanup failed: asset=\(localIdentifier), error=\(String(cString: sqlite3_errmsg(connection.db)))",
                            category: .database
                        )
                    }
                } else {
                    logError(
                        "Foreground pending asset cleanup preparation failed: asset=\(localIdentifier), error=\(String(cString: sqlite3_errmsg(connection.db)))",
                        category: .database
                    )
                }
                sqlite3_finalize(pendingStatement)
            }
        } else {
            logError(
                "Hash cache insert preparation failed: asset=\(localIdentifier), error=\(String(cString: sqlite3_errmsg(connection.db)))",
                category: .database
            )
        }

        sqlite3_finalize(statement)
        if inTransaction && !connection.commitTransaction() {
            logError(
                "Hash cache commit failed: asset=\(localIdentifier), error=\(String(cString: sqlite3_errmsg(connection.db)))",
                category: .database
            )
            connection.rollbackTransaction()
        }
    }
    
    /// Immich SQLite imports carry Immich's adjustment version when available
    /// but never a modification date; every version comparison path checks it
    /// against current PhotoKit state like a locally computed version.
    /// Never replace an existing (possibly JPEG+RAW) hash with import data:
    /// doing so would erase version, RAW and upload-state information.
    @discardableResult
    func batchSaveHashCache(items: [(localIdentifier: String, sha1Hash: String, fileSize: Int64, syncStatus: String, adjustmentVersion: String?)]) -> Bool {
        guard !items.isEmpty else { return true }
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] () -> Bool in
            guard let self else { return false }
            let db = self.connection.db
            guard self.connection.beginTransaction() else {
                logError("Could not begin hash import transaction", category: .database)
                return false
            }
            var committed = false
            defer { if !committed { self.connection.rollbackTransaction() } }

            let insertSQL = """
                INSERT OR IGNORE INTO hash_cache
                (asset_id, sha1_hash, is_on_server, calculated_at,
                 raw_hash, raw_on_server, has_raw, asset_modification_date,
                 asset_adjustment_version)
                VALUES (?, ?, 0, ?, NULL, 0, 0, NULL, ?);
                """
            // A remote receipt inferred from imported SQLite is applicable
            // only when the *current* cached checksum is the same.
            let serverSQL = """
                UPDATE hash_cache SET is_on_server = 1, checked_at = ?
                WHERE asset_id = ? AND sha1_hash = ?;
                """
            var insert: OpaquePointer?
            var server: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertSQL, -1, &insert, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(db, serverSQL, -1, &server, nil) == SQLITE_OK else {
                sqlite3_finalize(insert)
                sqlite3_finalize(server)
                logError("Could not prepare hash import statements: \(String(cString: sqlite3_errmsg(db)))", category: .database)
                return false
            }
            defer {
                sqlite3_finalize(insert)
                sqlite3_finalize(server)
            }

            let now = Date().timeIntervalSince1970
            for item in items {
                sqlite3_reset(insert)
                sqlite3_clear_bindings(insert)
                guard sqlite3_bind_text(insert, 1, (item.localIdentifier as NSString).utf8String, -1, nil) == SQLITE_OK,
                      sqlite3_bind_text(insert, 2, (item.sha1Hash as NSString).utf8String, -1, nil) == SQLITE_OK,
                      sqlite3_bind_double(insert, 3, now) == SQLITE_OK,
                      (item.adjustmentVersion.map {
                          sqlite3_bind_text(insert, 4, ($0 as NSString).utf8String, -1, nil)
                      } ?? sqlite3_bind_null(insert, 4)) == SQLITE_OK,
                      sqlite3_step(insert) == SQLITE_DONE else {
                    logError("Hash import insert failed: \(String(cString: sqlite3_errmsg(db)))", category: .database)
                    return false
                }

                if item.syncStatus == "checked" {
                    sqlite3_reset(server)
                    sqlite3_clear_bindings(server)
                    guard sqlite3_bind_double(server, 1, now) == SQLITE_OK,
                          sqlite3_bind_text(server, 2, (item.localIdentifier as NSString).utf8String, -1, nil) == SQLITE_OK,
                          sqlite3_bind_text(server, 3, (item.sha1Hash as NSString).utf8String, -1, nil) == SQLITE_OK,
                          sqlite3_step(server) == SQLITE_DONE else {
                        logError("Hash import server status update failed: \(String(cString: sqlite3_errmsg(db)))", category: .database)
                        return false
                    }
                    // The imported primary may match while a preserved RAW
                    // companion is still absent. Schedule that incomplete
                    // asset using the same queue rule as regular server checks.
                    guard self.enqueueIfMissingOnServerInternal(
                        localIdentifier: item.localIdentifier
                    ) else { return false }
                }
            }
            guard self.connection.commitTransaction() else {
                logError("Could not commit hash import transaction", category: .database)
                return false
            }
            committed = true
            return true
        }
    }
    
    /// Known (non-NULL) adjustment versions stored for the given assets.
    func storedAdjustmentVersions(for identifiers: [String]) -> [String: String] {
        guard !identifiers.isEmpty else { return [:] }
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return [:] }
            var statement: OpaquePointer?
            let sql = "SELECT asset_adjustment_version FROM hash_cache WHERE asset_id = ? AND asset_adjustment_version IS NOT NULL;"
            guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                logError("Could not prepare stored adjustment version lookup", category: .database)
                return [:]
            }
            defer { sqlite3_finalize(statement) }
            var versions: [String: String] = [:]
            for identifier in identifiers {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_text(statement, 1, (identifier as NSString).utf8String, -1, nil)
                if sqlite3_step(statement) == SQLITE_ROW,
                   let pointer = sqlite3_column_text(statement, 0) {
                    versions[identifier] = String(cString: pointer)
                }
            }
            return versions
        }
    }

    /// Import/legacy caches can hold a valid hash but no PhotoKit version.
    /// Return only unknown-version rows; no original media is requested.
    func unversionedHashCacheRows() -> [(localIdentifier: String, sha1Hash: String)] {
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return [] }
            var statement: OpaquePointer?
            let sql = """
                SELECT asset_id, sha1_hash
                FROM hash_cache
                WHERE asset_modification_date IS NULL;
                """
            guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                logError("Could not prepare unknown hash-version lookup", category: .database)
                return []
            }
            defer { sqlite3_finalize(statement) }
            var rows: [(localIdentifier: String, sha1Hash: String)] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let identifier = sqlite3_column_text(statement, 0),
                      let checksum = sqlite3_column_text(statement, 1) else { continue }
                rows.append((
                    localIdentifier: String(cString: identifier),
                    sha1Hash: String(cString: checksum)
                ))
            }
            return rows
        }
    }

    /// Return hashes missing either part of the PhotoKit metadata baseline.
    /// Immich imports provide a checksum and, from Immich databases that have
    /// `adjustment_time`, an adjustment version, but never a modification date.
    func hashCacheRowsNeedingPhotoKitBaseline() -> [(localIdentifier: String, sha1Hash: String)] {
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return [] }
            var statement: OpaquePointer?
            let sql = """
                SELECT h.asset_id, h.sha1_hash
                FROM hash_cache AS h
                LEFT JOIN local_photo_assets AS a ON a.asset_id = h.asset_id
                WHERE (h.asset_modification_date IS NULL
                   OR h.asset_adjustment_version IS NULL)
                  AND COALESCE(a.is_hidden, 0) = 0;
                """
            guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                logError("Could not prepare PhotoKit baseline lookup", category: .database)
                return []
            }
            defer { sqlite3_finalize(statement) }
            var rows: [(localIdentifier: String, sha1Hash: String)] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let identifier = sqlite3_column_text(statement, 0),
                      let checksum = sqlite3_column_text(statement, 1) else { continue }
                rows.append((
                    localIdentifier: String(cString: identifier),
                    sha1Hash: String(cString: checksum)
                ))
            }
            return rows
        }
    }

    /// Count eligible rows without materializing their identifiers or checksums.
    func countHashCacheRowsNeedingPhotoKitBaseline() -> Int {
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return 0 }
            var statement: OpaquePointer?
            let sql = """
                SELECT COUNT(*)
                FROM hash_cache AS h
                LEFT JOIN local_photo_assets AS a ON a.asset_id = h.asset_id
                WHERE (h.asset_modification_date IS NULL
                   OR h.asset_adjustment_version IS NULL)
                  AND COALESCE(a.is_hidden, 0) = 0;
                """
            guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                logError("Could not count PhotoKit baseline rows", category: .database)
                return 0
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    /// Keep the cursor predicate separate from the first-page query so
    /// SQLite can seek into the asset_id UNIQUE index rather than scanning prior pages.
    static func photoKitBaselinePageSQL(hasCursor: Bool) -> String {
        let cursorPredicate = hasCursor ? "AND h.asset_id > ?1" : ""
        let limitParameter = hasCursor ? "?2" : "?1"
        return """
            SELECT h.asset_id, h.sha1_hash
            FROM hash_cache AS h
            LEFT JOIN local_photo_assets AS a ON a.asset_id = h.asset_id
            WHERE (h.asset_modification_date IS NULL
               OR h.asset_adjustment_version IS NULL)
              AND COALESCE(a.is_hidden, 0) = 0
              \(cursorPredicate)
            ORDER BY h.asset_id
            LIMIT \(limitParameter);
            """
    }

    /// Keyset pagination bounds the number of cached rows held in memory.
    /// The cursor is based on the stable asset ID, so updating or invalidating
    /// a previously visited row cannot shift the subsequent page.
    func hashCacheRowsNeedingPhotoKitBaseline(
        after identifier: String?,
        limit: Int
    ) -> [(localIdentifier: String, sha1Hash: String)] {
        guard limit > 0 else { return [] }
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return [] }
            var statement: OpaquePointer?
            let sql = Self.photoKitBaselinePageSQL(hasCursor: identifier != nil)
            guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                logError("Could not prepare paged PhotoKit baseline lookup", category: .database)
                return []
            }
            defer { sqlite3_finalize(statement) }
            if let identifier {
                sqlite3_bind_text(statement, 1, (identifier as NSString).utf8String, -1, nil)
                sqlite3_bind_int(statement, 2, Int32(min(limit, Int(Int32.max))))
            } else {
                sqlite3_bind_int(statement, 1, Int32(min(limit, Int(Int32.max))))
            }
            var rows: [(localIdentifier: String, sha1Hash: String)] = []
            rows.reserveCapacity(limit)
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let identifier = sqlite3_column_text(statement, 0),
                      let checksum = sqlite3_column_text(statement, 1) else { continue }
                rows.append((
                    localIdentifier: String(cString: identifier),
                    sha1Hash: String(cString: checksum)
                ))
            }
            return rows
        }
    }

    /// Store current PhotoKit metadata without reading or hashing media bytes.
    /// Only rows with the same checksum captured by the caller are updated,
    /// so concurrent hashing cannot be overwritten by a stale baseline.
    /// A row without any version evidence (imported or legacy: date AND
    /// adjustment version both NULL) is stamped, never invalidated: absence of
    /// evidence is not evidence of a change. Only evidence that contradicts
    /// current PhotoKit state (stored adjustment version differs, or a stored date
    /// disagrees) invalidates the row. Filled and invalidated counts are kept
    /// separate so an invalidation can never be logged as a successful fill.
    @discardableResult
    func backfillPhotoKitVersionMetadata(
        _ updates: [(
            localIdentifier: String,
            sha1Hash: String,
            modificationDate: Date?,
            adjustmentVersion: String
        )]
    ) -> (filled: Int, invalidated: Int) {
        guard !updates.isEmpty else { return (0, 0) }
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return (0, 0) }
            guard self.connection.beginTransaction() else {
                logError("Could not begin PhotoKit baseline backfill", category: .database)
                return (0, 0)
            }
            var committed = false
            defer { if !committed { self.connection.rollbackTransaction() } }
            var statement: OpaquePointer?
            let sql = """
                UPDATE hash_cache
                SET asset_modification_date = COALESCE(?, asset_modification_date),
                    asset_adjustment_version = ?
                WHERE asset_id = ? AND sha1_hash = ?
                  AND (asset_modification_date IS NULL OR asset_adjustment_version IS NULL);
                """
            guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                logError("Could not prepare PhotoKit baseline backfill", category: .database)
                return (0, 0)
            }
            defer { sqlite3_finalize(statement) }
            var filled = 0
            var invalidated = 0
            for update in updates {
                var existingStatement: OpaquePointer?
                guard sqlite3_prepare_v2(
                    self.connection.db,
                    "SELECT h.asset_modification_date, h.asset_adjustment_version, "
                  + "COALESCE((SELECT a.is_hidden FROM local_photo_assets a WHERE a.asset_id = h.asset_id), 0) "
                  + "FROM hash_cache h WHERE h.asset_id = ? AND h.sha1_hash = ? LIMIT 1;",
                    -1,
                    &existingStatement,
                    nil
                ) == SQLITE_OK else {
                    sqlite3_finalize(existingStatement)
                    logError("Could not inspect PhotoKit baseline row", category: .database)
                    return (0, 0)
                }
                sqlite3_bind_text(existingStatement, 1, (update.localIdentifier as NSString).utf8String, -1, nil)
                sqlite3_bind_text(existingStatement, 2, (update.sha1Hash as NSString).utf8String, -1, nil)
                let existingResult = sqlite3_step(existingStatement)
                let storedDate: Date? = existingResult == SQLITE_ROW && sqlite3_column_type(existingStatement, 0) != SQLITE_NULL
                    ? Date(timeIntervalSince1970: sqlite3_column_double(existingStatement, 0))
                    : nil
                let storedAdjustmentVersion = existingResult == SQLITE_ROW
                    ? sqlite3_column_text(existingStatement, 1).map { String(cString: $0) } : nil
                let adjustmentVersionMissing = existingResult == SQLITE_ROW && storedAdjustmentVersion == nil
                let isHidden = existingResult == SQLITE_ROW && sqlite3_column_int(existingStatement, 2) != 0
                sqlite3_finalize(existingStatement)
                // Photos hidden from the foreground grid cannot be safely
                // rebuilt by the visible hash pipeline. Keep prior evidence.
                if isHidden { continue }

                // Invalidate only on contradicted evidence: a stored
                // adjustment version that differs, or a stored legacy date that
                // disagrees with the current PhotoKit date. Rows with NO
                // evidence at all (Immich imports, legacy upgrades: both
                // NULL) are stamped with the current baseline instead;
                // deleting them re-queued every imported asset for a full
                // rehash on every launch.
                let adjustmentVersionChanged = storedAdjustmentVersion != nil &&
                    storedAdjustmentVersion != update.adjustmentVersion
                let legacyDateChanged = adjustmentVersionMissing && storedDate != nil &&
                    storedDate?.timeIntervalSince1970 != update.modificationDate?.timeIntervalSince1970
                if adjustmentVersionChanged || legacyDateChanged {
                    for sql in [
                        "DELETE FROM hash_cache WHERE asset_id = ? AND sha1_hash = ?;",
                        "DELETE FROM uploaded_assets WHERE asset_id = ?;",
                        "DELETE FROM upload_jobs WHERE asset_id = ? AND status = 'completed';",
                        "INSERT OR IGNORE INTO foreground_photo_pending_assets(asset_id) VALUES (?);"
                    ] {
                        var invalidationStatement: OpaquePointer?
                        guard sqlite3_prepare_v2(self.connection.db, sql, -1, &invalidationStatement, nil) == SQLITE_OK else {
                            sqlite3_finalize(invalidationStatement)
                            logError("Could not prepare PhotoKit baseline invalidation", category: .database)
                            return (0, 0)
                        }
                        sqlite3_bind_text(invalidationStatement, 1, (update.localIdentifier as NSString).utf8String, -1, nil)
                        if sql.contains("sha1_hash") {
                            sqlite3_bind_text(invalidationStatement, 2, (update.sha1Hash as NSString).utf8String, -1, nil)
                        }
                        guard sqlite3_step(invalidationStatement) == SQLITE_DONE else {
                            sqlite3_finalize(invalidationStatement)
                            logError("PhotoKit baseline invalidation failed", category: .database)
                            return (0, 0)
                        }
                        sqlite3_finalize(invalidationStatement)
                    }
                    invalidated += 1
                    continue
                }

                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                if let modificationDate = update.modificationDate {
                    guard sqlite3_bind_double(statement, 1, modificationDate.timeIntervalSince1970) == SQLITE_OK else {
                        logError("PhotoKit baseline date bind failed", category: .database)
                        return (0, 0)
                    }
                } else if sqlite3_bind_null(statement, 1) != SQLITE_OK {
                    logError("PhotoKit baseline date bind failed", category: .database)
                    return (0, 0)
                }
                guard sqlite3_bind_text(statement, 2, (update.adjustmentVersion as NSString).utf8String, -1, nil) == SQLITE_OK,
                      sqlite3_bind_text(statement, 3, (update.localIdentifier as NSString).utf8String, -1, nil) == SQLITE_OK,
                      sqlite3_bind_text(statement, 4, (update.sha1Hash as NSString).utf8String, -1, nil) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE else {
                    logError("PhotoKit baseline backfill failed", category: .database)
                    return (0, 0)
                }
                filled += Int(sqlite3_changes(self.connection.db))
            }
            guard self.connection.commitTransaction() else {
                logError("Could not commit PhotoKit baseline backfill", category: .database)
                return (0, 0)
            }
            committed = true
            return (filled, invalidated)
        }
    }

    /// One-time baseline for pre-versioned hashes. This records PhotoKit's
    /// current modification date, NOT proof that imported bytes equal current
    /// media. The caller must knowingly accept that historical limitation.
    /// Only fill still-NULL rows with the same checksum seen at snapshot time,
    /// so concurrent hashing cannot be overwritten.
    @discardableResult
    func backfillUnversionedHashDates(
        _ updates: [(localIdentifier: String, sha1Hash: String, modificationDate: Date)]
    ) -> Int {
        guard !updates.isEmpty else { return 0 }
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return 0 }
            guard self.connection.beginTransaction() else {
                logError("Could not begin unknown hash-version backfill", category: .database)
                return 0
            }
            var committed = false
            defer { if !committed { self.connection.rollbackTransaction() } }
            var statement: OpaquePointer?
            let sql = """
                UPDATE hash_cache
                SET asset_modification_date = ?
                WHERE asset_id = ? AND sha1_hash = ?
                  AND asset_modification_date IS NULL;
                """
            guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                logError("Could not prepare unknown hash-version backfill", category: .database)
                return 0
            }
            defer { sqlite3_finalize(statement) }
            var written = 0
            for update in updates {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                guard sqlite3_bind_double(statement, 1, update.modificationDate.timeIntervalSince1970) == SQLITE_OK,
                      sqlite3_bind_text(statement, 2, (update.localIdentifier as NSString).utf8String, -1, nil) == SQLITE_OK,
                      sqlite3_bind_text(statement, 3, (update.sha1Hash as NSString).utf8String, -1, nil) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE else {
                    logError("Unknown hash-version backfill failed", category: .database)
                    return 0
                }
                written += Int(sqlite3_changes(self.connection.db))
            }
            guard self.connection.commitTransaction() else {
                logError("Could not commit unknown hash-version backfill", category: .database)
                return 0
            }
            committed = true
            return written
        }
    }

    // MARK: - Query Methods
    
    func getHashCache(localIdentifier: String) -> HashCacheRecord? {
        connection.ensureInitialized()
        var record: HashCacheRecord?
        
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }
            record = self.getHashCacheInternal(localIdentifier: localIdentifier)
        }
        
        return record
    }
    
    private func getHashCacheInternal(localIdentifier: String) -> HashCacheRecord? {
        let sql = "SELECT * FROM hash_cache WHERE asset_id = ?;"
        var statement: OpaquePointer?
        var record: HashCacheRecord?
        
        if sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, (localIdentifier as NSString).utf8String, -1, nil)
            
            if sqlite3_step(statement) == SQLITE_ROW {
                let calculatedAt = sqlite3_column_double(statement, 4)
                let checkedAt = sqlite3_column_type(statement, 5) != SQLITE_NULL ? sqlite3_column_double(statement, 5) : 0
                
                record = HashCacheRecord(
                    id: Int(sqlite3_column_int(statement, 0)),
                    localIdentifier: String(cString: sqlite3_column_text(statement, 1)),
                    sha1Hash: String(cString: sqlite3_column_text(statement, 2)),
                    fileSize: 0,
                    syncStatus: sqlite3_column_int(statement, 3) == 1 ? "checked" : "pending",
                    isOnServer: sqlite3_column_int(statement, 3) == 1,
                    calculatedAt: String(format: "%.0f", calculatedAt),
                    checkedAt: checkedAt > 0 ? String(format: "%.0f", checkedAt) : nil
                )
            }
        }
        
        sqlite3_finalize(statement)
        return record
    }
    
    /// A bounded, batched cache-presence lookup for upload diagnostics.
    /// It avoids one synchronous database dispatch and one log per asset.
    func cachedHashIdentifiers(for identifiers: [String]) -> Set<String>? {
        guard !identifiers.isEmpty else { return [] }
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] () -> Set<String>? in
            guard let self else { return nil }
            let db = self.connection.db
            let uniqueIdentifiers = Array(Set(identifiers))
            var cached = Set<String>()
            // Stay below SQLite's older 999-parameter limit.
            for start in stride(from: 0, to: uniqueIdentifiers.count, by: 400) {
                let end = min(start + 400, uniqueIdentifiers.count)
                let batch = Array(uniqueIdentifiers[start..<end])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                let sql = "SELECT asset_id FROM hash_cache WHERE asset_id IN (\(placeholders));"
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                    sqlite3_finalize(statement)
                    logError("Could not prepare hash cache preflight query", category: .database)
                    return nil
                }
                var valid = true
                for (index, identifier) in batch.enumerated() {
                    if sqlite3_bind_text(
                        statement, Int32(index + 1), (identifier as NSString).utf8String,
                        -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                    ) != SQLITE_OK {
                        valid = false
                        break
                    }
                }
                if valid {
                    while true {
                        let result = sqlite3_step(statement)
                        if result == SQLITE_ROW {
                            if let id = sqlite3_column_text(statement, 0) {
                                cached.insert(String(cString: id))
                            }
                        } else if result == SQLITE_DONE {
                            break
                        } else {
                            valid = false
                            break
                        }
                    }
                }
                sqlite3_finalize(statement)
                guard valid else {
                    logError("Hash cache preflight query failed", category: .database)
                    return nil
                }
            }
            return cached
        }
    }

    // MARK: - Update Methods
    
    func updateHashCacheServerStatus(localIdentifier: String, isOnServer: Bool) {
        connection.ensureInitialized()
        
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }
            guard self.connection.beginTransaction() else { return }
            self.updateHashCacheServerStatusInternal(localIdentifier: localIdentifier, isOnServer: isOnServer)
            if self.connection.commitTransaction() == false {
                self.connection.rollbackTransaction()
            }
        }
    }
    
    private func updateHashCacheServerStatusInternal(localIdentifier: String, isOnServer: Bool) {
        let sql = """
        UPDATE hash_cache
        SET is_on_server = ?, checked_at = ?
        WHERE asset_id = ?;
        """
        
        var statement: OpaquePointer?
        
        if sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_int(statement, 1, isOnServer ? 1 : 0)
            sqlite3_bind_double(statement, 2, Date().timeIntervalSince1970)
            sqlite3_bind_text(statement, 3, (localIdentifier as NSString).utf8String, -1, nil)
            sqlite3_step(statement)
        }
        
        sqlite3_finalize(statement)
        enqueueIfMissingOnServerInternal(localIdentifier: localIdentifier)
    }

    @discardableResult
    private func enqueueIfMissingOnServerInternal(localIdentifier: String) -> Bool {
        let sql = """
        INSERT OR IGNORE INTO background_upload_queue (asset_id, enqueued_at)
        SELECT asset_id, ?
        FROM hash_cache
        WHERE asset_id = ?
          AND checked_at IS NOT NULL
          AND (is_on_server = 0 OR (has_raw = 1 AND raw_on_server = 0));
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            logError("Could not prepare missing-resource upload queue insert", category: .database)
            return false
        }
        defer { sqlite3_finalize(statement) }
        let success =
            sqlite3_bind_double(statement, 1, Date().timeIntervalSince1970) == SQLITE_OK &&
            sqlite3_bind_text(
                statement, 2, (localIdentifier as NSString).utf8String,
                -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            ) == SQLITE_OK &&
            sqlite3_step(statement) == SQLITE_DONE
        if !success {
            logError("Could not queue asset with missing resources: \(localIdentifier)", category: .database)
        }
        return success
    }
    
    func updateMultiResourceHashCacheServerStatus(
        localIdentifier: String,
        primaryOnServer: Bool,
        rawOnServer: Bool
    ) {
        connection.ensureInitialized()
        
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }
            guard self.connection.beginTransaction() else { return }
            self.updateMultiResourceHashCacheServerStatusInternal(
                localIdentifier: localIdentifier,
                primaryOnServer: primaryOnServer,
                rawOnServer: rawOnServer
            )
            if self.connection.commitTransaction() == false {
                self.connection.rollbackTransaction()
            }
        }
    }
    
    private func updateMultiResourceHashCacheServerStatusInternal(
        localIdentifier: String,
        primaryOnServer: Bool,
        rawOnServer: Bool
    ) {
        let sql = """
        UPDATE hash_cache
        SET is_on_server = ?, raw_on_server = ?, checked_at = ?
        WHERE asset_id = ?;
        """
        
        var statement: OpaquePointer?
        
        if sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_int(statement, 1, primaryOnServer ? 1 : 0)
            sqlite3_bind_int(statement, 2, rawOnServer ? 1 : 0)
            sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970)
            sqlite3_bind_text(statement, 4, (localIdentifier as NSString).utf8String, -1, nil)
            sqlite3_step(statement)
        }
        
        sqlite3_finalize(statement)
        enqueueIfMissingOnServerInternal(localIdentifier: localIdentifier)
    }
    

    /// Verify a bounded set of currently accessible PhotoKit IDs using indexed
    /// SQLite membership checks. One transaction and two set-based writes
    /// replace one transaction and several queries per individual asset.
    ///
    /// The caller holds ServerAssetVerificationGate, preventing a server delta
    /// from changing the cached checksum set during this verification.
    /// A failed transaction leaves checked_at NULL so a later run can retry.
    func verifyHashCacheBatch(
        identifiers: [String],
        ownerId: String?
    ) -> [CloudMetadataCandidate]? {
        guard !identifiers.isEmpty else { return [] }
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return nil }
            guard self.connection.beginTransaction() else { return nil }
            let placeholders = Array(repeating: "?", count: identifiers.count).joined(separator: ",")
            let now = Date().timeIntervalSince1970
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

            func bindIds(_ statement: OpaquePointer?, startingAt first: Int32) -> Bool {
                for (offset, identifier) in identifiers.enumerated() {
                    let status = sqlite3_bind_text(
                        statement, first + Int32(offset),
                        (identifier as NSString).utf8String, -1, transient
                    )
                    if status != SQLITE_OK { return false }
                }
                return true
            }

            func execute(_ sql: String) -> Bool {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                    sqlite3_finalize(statement)
                    return false
                }
                defer { sqlite3_finalize(statement) }
                return sqlite3_bind_double(statement, 1, now) == SQLITE_OK
                    && bindIds(statement, startingAt: 2)
                    && sqlite3_step(statement) == SQLITE_DONE
            }

            // A verified upload receipt takes priority; otherwise match the
            // original SHA1 against source_checksum or checksum for assets
            // without a source_checksum. The same predicate applies to RAW.
            let verifySQL = """
                UPDATE hash_cache AS h SET
                  is_on_server = CASE WHEN
                    EXISTS (SELECT 1 FROM uploaded_assets u
                            WHERE u.asset_id = h.asset_id
                              AND u.resource_type IN ('primary', 'photo'))
                    OR (h.has_raw = 0 AND EXISTS (
                          SELECT 1 FROM uploaded_assets u WHERE u.asset_id = h.asset_id
                            AND u.resource_type = 'raw'))
                    OR EXISTS (SELECT 1 FROM server_assets_cache s
                               WHERE s.source_checksum = h.sha1_hash)
                    OR EXISTS (SELECT 1 FROM server_assets_cache s
                               WHERE s.checksum = h.sha1_hash AND s.source_checksum IS NULL)
                    THEN 1 ELSE 0 END,
                  raw_on_server = CASE WHEN h.has_raw = 1 AND (
                    EXISTS (SELECT 1 FROM uploaded_assets u
                            WHERE u.asset_id = h.asset_id AND u.resource_type = 'raw')
                    OR EXISTS (SELECT 1 FROM server_assets_cache s
                               WHERE s.source_checksum = h.raw_hash)
                    OR EXISTS (SELECT 1 FROM server_assets_cache s
                               WHERE s.checksum = h.raw_hash AND s.source_checksum IS NULL)
                    ) THEN 1 ELSE 0 END,
                  checked_at = ?
                WHERE h.checked_at IS NULL AND h.asset_id IN (\(placeholders));
                """
            let queueSQL = """
                INSERT OR IGNORE INTO background_upload_queue (asset_id, enqueued_at)
                SELECT h.asset_id, ? FROM hash_cache h
                WHERE h.asset_id IN (\(placeholders))
                  AND h.checked_at IS NOT NULL
                  AND (h.is_on_server = 0 OR (h.has_raw = 1 AND h.raw_on_server = 0));
                """
            guard execute(verifySQL), execute(queueSQL) else {
                self.connection.rollbackTransaction()
                logError("Batch checksum verification failed: \(self.connection.lastErrorMessage)", category: .database)
                return nil
            }

            // Resolve remote asset metadata with indexed joins rather than
            // looking it up individually for every checked asset. Receipt
            // matches override checksum matches, preserving upload ownership.
            var matches: [String: CloudMetadataCandidate] = [:]
            if let ownerId {
                func collect(_ sql: String) -> Bool {
                    var statement: OpaquePointer?
                    guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                        sqlite3_finalize(statement)
                        return false
                    }
                    defer { sqlite3_finalize(statement) }
                    guard bindIds(statement, startingAt: 1),
                          sqlite3_bind_text(
                              statement, Int32(identifiers.count + 1),
                              (ownerId as NSString).utf8String, -1, transient
                          ) == SQLITE_OK else { return false }
                    while true {
                        let status = sqlite3_step(statement)
                        if status == SQLITE_DONE { return true }
                        guard status == SQLITE_ROW,
                              let id = sqlite3_column_text(statement, 0),
                              let remoteId = sqlite3_column_text(statement, 1)
                        else { return false }
                        let assetId = String(cString: id)
                        matches[assetId] = CloudMetadataCandidate(
                            assetId: assetId,
                            immichId: String(cString: remoteId),
                            serverICloudId: sqlite3_column_text(statement, 2).map { String(cString: $0) },
                            sourceChecksum: sqlite3_column_text(statement, 3).map { String(cString: $0) },
                            serverAdjustmentVersion: sqlite3_column_text(statement, 4).map { String(cString: $0) },
                            verifiedAdjustmentVersion: sqlite3_column_text(statement, 5).map { String(cString: $0) }
                        )
                    }
                }

                // Split source-checksum and fallback-checksum branches to
                // keep their respective SQLite indexes usable. CROSS JOIN
                // preserves the bounded identifier lookup as the outer loop.
                // Receipt matches do not prove byte equality, so the local
                // version is attached only when the primary hash matches.
                let versionColumns = """
                    s.adjustment_version,
                    CASE WHEN COALESCE(s.source_checksum, s.checksum) = h.sha1_hash
                         THEN h.asset_adjustment_version END
                    """
                let sourceMatches = """
                    SELECT h.asset_id, s.immich_id, s.icloud_id, s.source_checksum, \(versionColumns)
                    FROM hash_cache h
                    CROSS JOIN server_assets_cache s INDEXED BY idx_server_cache_source_checksum
                    WHERE h.asset_id IN (\(placeholders))
                      AND s.source_checksum = h.sha1_hash AND s.owner_id = ?;
                    """
                let checksumMatches = """
                    SELECT h.asset_id, s.immich_id, s.icloud_id, s.source_checksum, \(versionColumns)
                    FROM hash_cache h
                    CROSS JOIN server_assets_cache s INDEXED BY idx_server_cache_checksum
                    WHERE h.asset_id IN (\(placeholders))
                      AND s.checksum = h.sha1_hash AND s.source_checksum IS NULL
                      AND s.owner_id = ?;
                    """
                let receiptMatches = """
                    SELECT h.asset_id, s.immich_id, s.icloud_id, s.source_checksum, \(versionColumns)
                    FROM hash_cache h
                    JOIN uploaded_assets u ON u.asset_id = h.asset_id
                      AND u.resource_type IN ('primary', 'photo', 'jpeg', 'video', 'raw')
                    JOIN server_assets_cache s ON s.immich_id = u.immich_id
                    WHERE h.asset_id IN (\(placeholders))
                      AND h.is_on_server = 1 AND s.owner_id = ?
                    -- collect() keeps the last match per asset. Companion RAW
                    -- and Live Photo video receipts must come before the main
                    -- image receipt, so the primary image wins deterministically.
                    ORDER BY CASE WHEN u.resource_type IN ('raw', 'video') THEN 0 ELSE 1 END,
                             u.id ASC;
                    """
                guard collect(sourceMatches), collect(checksumMatches), collect(receiptMatches) else {
                    self.connection.rollbackTransaction()
                    logError("Batch metadata lookup failed: \(self.connection.lastErrorMessage)", category: .database)
                    return nil
                }
            }
            guard self.connection.commitTransaction() else {
                self.connection.rollbackTransaction()
                return nil
            }
            return Array(matches.values)
        }
    }

    func batchUpdateHashCacheServerStatus(results: [(String, Bool)]) {
        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }
            
            self.connection.beginTransaction()
            
            for (localIdentifier, isOnServer) in results {
                self.updateHashCacheServerStatusInternal(localIdentifier: localIdentifier, isOnServer: isOnServer)
            }
            
            self.connection.commitTransaction()
        }
    }
    
    // MARK: - Async Query Methods
    
    func getAssetsOnServerAsync(completion: @escaping (Set<String>) -> Void) {
        connection.dbQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            
            let sql = "SELECT asset_id FROM hash_cache WHERE is_on_server = 1;"
            var statement: OpaquePointer?
            var ids: Set<String> = []
            
            if sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK {
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let cString = sqlite3_column_text(statement, 0) {
                        let identifier = String(cString: cString)
                        if !identifier.isEmpty {
                            ids.insert(identifier)
                        }
                    }
                }
            }
            
            sqlite3_finalize(statement)
            
            DispatchQueue.main.async {
                completion(ids)
            }
        }
    }
    
    func getAllSyncStatusAsync(uploadedResourceTypes: [String: Set<String>], hasServerCache: Bool, completion: @escaping (PhotoStatusTable) -> Void) {
        connection.dbQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(PhotoStatusTable()) }
                return
            }
            
            var statusMap = PhotoStatusTable()
            var statement: OpaquePointer?
            
            let hashSql = "SELECT asset_id, is_on_server, checked_at, raw_hash, raw_on_server, has_raw, live_video_missing FROM hash_cache;"
            if sqlite3_prepare_v2(self.connection.db, hashSql, -1, &statement, nil) == SQLITE_OK {
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let cString = sqlite3_column_text(statement, 0) {
                        let identifier = String(cString: cString)
                        let primaryOnServer = sqlite3_column_int(statement, 1) == 1
                        let hasBeenChecked = sqlite3_column_type(statement, 2) != SQLITE_NULL
                        let hasRAW = sqlite3_column_int(statement, 5) == 1
                        let rawOnServer = sqlite3_column_int(statement, 4) == 1
                        
                        let uploadedTypes = uploadedResourceTypes[identifier] ?? []
                        let hasUploadedNonRAW = !uploadedTypes.isEmpty && uploadedTypes.contains(where: { $0 != "raw" })
                        let hasUploadedRAW = uploadedTypes.contains("raw")
                        
                        var isFullyUploaded = false
                        
                        if hasRAW {
                            let primaryComplete = hasUploadedNonRAW || primaryOnServer
                            let rawComplete = hasUploadedRAW || rawOnServer
                            isFullyUploaded = primaryComplete && rawComplete
                        } else {
                            let hasUploadedPrimary = hasUploadedNonRAW || hasUploadedRAW
                            isFullyUploaded = hasUploadedPrimary || primaryOnServer
                        }
                        if sqlite3_column_int(statement, 6) == 1 { isFullyUploaded = false }
                        
                        if !hasBeenChecked && hasServerCache {
                            statusMap[identifier] = .pending
                        } else if isFullyUploaded {
                            statusMap[identifier] = .uploaded
                        } else if hasBeenChecked {
                            // Already checked - show as not uploaded
                            statusMap[identifier] = .notUploaded
                        } else if hasServerCache {
                            // Has server cache but not checked yet - show as pending
                            statusMap[identifier] = .pending
                        } else {
                            // No server cache - assume not uploaded
                            statusMap[identifier] = .notUploaded
                        }
                    }
                }
            }
            sqlite3_finalize(statement)
            
            DispatchQueue.main.async {
                completion(statusMap)
            }
        }
    }
    
    func getAssetsNeedingHashAsync(allIdentifiers: [String], completion: @escaping ([String]) -> Void) {
        guard !allIdentifiers.isEmpty else {
            DispatchQueue.main.async { completion([]) }
            return
        }
        connection.dbQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion([]) }
                return
            }

            // Delta launches usually supply 0–10 identifiers. Avoid selecting
            // every cached hash just to check a few (or zero) PhotoKit assets.
            // Keep a full-table branch for one-time bootstrap's large batches.
            var needingHash: [String] = []
            if allIdentifiers.count > 2_000 {
                var statement: OpaquePointer?
                var known: Set<String> = []
                guard sqlite3_prepare_v2(
                    self.connection.db, "SELECT asset_id FROM hash_cache;",
                    -1, &statement, nil
                ) == SQLITE_OK else {
                    sqlite3_finalize(statement)
                    DispatchQueue.main.async { completion(allIdentifiers) }
                    return
                }
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let id = sqlite3_column_text(statement, 0) {
                        known.insert(String(cString: id))
                    }
                }
                sqlite3_finalize(statement)
                needingHash = allIdentifiers.filter { !known.contains($0) }
            } else {
                let sql = "SELECT 1 FROM hash_cache WHERE asset_id = ? LIMIT 1;"
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                    sqlite3_finalize(statement)
                    DispatchQueue.main.async { completion(allIdentifiers) }
                    return
                }
                for identifier in allIdentifiers {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    sqlite3_bind_text(statement, 1, (identifier as NSString).utf8String, -1, nil)
                    if sqlite3_step(statement) != SQLITE_ROW {
                        needingHash.append(identifier)
                    }
                }
                sqlite3_finalize(statement)
            }
            DispatchQueue.main.async { completion(needingHash) }
        }
    }

    func getHashesNeedingCheckAsync(completion: @escaping ([(String, String)]) -> Void) {
        connection.dbQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            
            let sql = "SELECT asset_id, sha1_hash FROM hash_cache WHERE is_on_server = 0;"
            var statement: OpaquePointer?
            var hashes: [(String, String)] = []
            
            if sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK {
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let idCString = sqlite3_column_text(statement, 0),
                       let hashCString = sqlite3_column_text(statement, 1) {
                        let identifier = String(cString: idCString)
                        let hash = String(cString: hashCString)
                        hashes.append((identifier, hash))
                    }
                }
            }
            sqlite3_finalize(statement)
            
            DispatchQueue.main.async {
                completion(hashes)
            }
        }
    }
    
    func getHashesNotOnServerAsync(completion: @escaping ([(String, String)]) -> Void) {
        connection.dbQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            
            let sql = "SELECT asset_id, sha1_hash FROM hash_cache WHERE is_on_server = 0;"
            var statement: OpaquePointer?
            var hashes: [(String, String)] = []
            
            if sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK {
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let idCString = sqlite3_column_text(statement, 0),
                       let hashCString = sqlite3_column_text(statement, 1) {
                        let identifier = String(cString: idCString)
                        let hash = String(cString: hashCString)
                        hashes.append((identifier, hash))
                    }
                }
            }
            sqlite3_finalize(statement)
            
            DispatchQueue.main.async {
                completion(hashes)
            }
        }
    }
    
    /// Invalidate only checks affected by a remote delta. Run before changing the
    /// server cache/ACK so a crash cannot strand a stale negative result.
    /// Full sync invalidates every check but keeps the computed hashes.
    @discardableResult
    func invalidateHashChecksForServerChanges(checksums: [String], fullReset: Bool) -> Bool {
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return false }
            let unique = Array(Set(checksums))
            guard fullReset || !unique.isEmpty else { return true }
            guard self.connection.beginTransaction() else { return false }
            var invalidatedCount = 0

            // sha1_hash/raw_hash are unindexed, so each batch is a full scan; 4000
            // (8000 bound params) keeps a typical sync batch to one scan.
            let batches: [[String]] = fullReset ? [[]] : stride(from: 0, to: unique.count, by: 4000).map {
                Array(unique[$0..<min($0 + 4000, unique.count)])
            }
            for batch in batches {
                let sql: String
                if fullReset {
                    sql = "UPDATE hash_cache SET checked_at = NULL WHERE checked_at IS NOT NULL;"
                } else {
                    let args = Array(repeating: "?", count: batch.count).joined(separator: ",")
                    sql = """
                        UPDATE hash_cache SET checked_at = NULL
                        WHERE checked_at IS NOT NULL
                          AND (sha1_hash IN (\(args)) OR raw_hash IN (\(args)));
                        """
                }
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                    sqlite3_finalize(statement)
                    self.connection.rollbackTransaction()
                    return false
                }
                if !fullReset {
                    for (index, checksum) in batch.enumerated() {
                        sqlite3_bind_text(statement, Int32(index + 1), (checksum as NSString).utf8String, -1, nil)
                        sqlite3_bind_text(statement, Int32(index + 1 + batch.count), (checksum as NSString).utf8String, -1, nil)
                    }
                }
                let success = sqlite3_step(statement) == SQLITE_DONE
                if success { invalidatedCount += Int(sqlite3_changes(self.connection.db)) }
                sqlite3_finalize(statement)
                guard success else {
                    self.connection.rollbackTransaction()
                    return false
                }
            }
            guard self.connection.commitTransaction() else {
                self.connection.rollbackTransaction()
                return false
            }
            logInfo(
                "Hash verification invalidation: fullReset=\(fullReset), checksums=\(unique.count), invalidated=\(invalidatedCount)",
                category: .hash
            )
            return true
        }
    }

    /// Restore unchecked verification for metadata work that could not be
    /// delivered. Batched updates keep one transaction and leave unrelated
    /// asset statuses intact; the next normal pipeline can rediscover these IDs.
    @discardableResult
    func invalidateHashChecksForLocalIdentifiers(_ identifiers: [String]) -> Bool {
        guard !identifiers.isEmpty else { return true }
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self, self.connection.beginTransaction() else { return false }
            let unique = Array(Set(identifiers))
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for start in stride(from: 0, to: unique.count, by: 300) {
                let batch = unique[start..<min(start + 300, unique.count)]
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                let sql = """
                    UPDATE hash_cache SET checked_at = NULL
                    WHERE checked_at IS NOT NULL AND asset_id IN (\(placeholders));
                    """
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                    sqlite3_finalize(statement)
                    self.connection.rollbackTransaction()
                    return false
                }
                var didBind = true
                for (index, identifier) in batch.enumerated() {
                    if sqlite3_bind_text(
                        statement, Int32(index + 1),
                        (identifier as NSString).utf8String, -1, transient
                    ) != SQLITE_OK {
                        didBind = false
                        break
                    }
                }
                let success = didBind && sqlite3_step(statement) == SQLITE_DONE
                sqlite3_finalize(statement)
                guard success else {
                    logError("Failed to invalidate metadata retry IDs: \(self.connection.lastErrorMessage)", category: .database)
                    self.connection.rollbackTransaction()
                    return false
                }
            }
            guard self.connection.commitTransaction() else {
                self.connection.rollbackTransaction()
                return false
            }
            logInfo("Hash checks requeued for undelivered metadata: assets=\(unique.count)", category: .hash)
            return true
        }
    }

    /// Whether a cached hash was not compared with the current server yet.
    func hasUncheckedHashes() -> Bool {
        connection.ensureInitialized()
        return connection.dbQueue.sync {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = "SELECT 1 FROM hash_cache WHERE checked_at IS NULL LIMIT 1;"
            guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                logError("Could not look for unchecked hashes: \(connection.lastErrorMessage)", category: .database)
                return true
            }
            return sqlite3_step(statement) != SQLITE_DONE
        }
    }

    func getMultiResourceHashesNotFullyOnServerAsync(completion: @escaping ([MultiResourceHashRecord]) -> Void) {
        connection.dbQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            
            let sql = """
                SELECT asset_id, sha1_hash, raw_hash, has_raw, is_on_server, raw_on_server
                FROM hash_cache
                WHERE checked_at IS NULL;
            """
            var statement: OpaquePointer?
            var records: [MultiResourceHashRecord] = []
            
            if sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK {
                while sqlite3_step(statement) == SQLITE_ROW {
                    if let idCString = sqlite3_column_text(statement, 0),
                       let hashCString = sqlite3_column_text(statement, 1) {
                        let assetId = String(cString: idCString)
                        let primaryHash = String(cString: hashCString)
                        let rawHash = sqlite3_column_text(statement, 2).map { String(cString: $0) }
                        let hasRAW = sqlite3_column_int(statement, 3) == 1
                        let primaryOnServer = sqlite3_column_int(statement, 4) == 1
                        let rawOnServer = sqlite3_column_int(statement, 5) == 1
                        
                        records.append(MultiResourceHashRecord(
                            assetId: assetId,
                            primaryHash: primaryHash,
                            rawHash: rawHash,
                            hasRAW: hasRAW,
                            primaryOnServer: primaryOnServer,
                            rawOnServer: rawOnServer
                        ))
                    }
                }
            }
            sqlite3_finalize(statement)
            
            DispatchQueue.main.async {
                completion(records)
            }
        }
    }
    

    // MARK: - Durable Local Photo Inventory

    /// The completion marker distinguishes a reliable inventory from a
    /// migration interrupted between batches (or an older database).
    func isLocalPhotoInventoryReady() -> Bool {
        connection.ensureInitialized()
        return connection.dbQueue.sync {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            return sqlite3_prepare_v2(
                connection.db,
                "SELECT is_ready FROM local_photo_inventory_state WHERE id = 1;",
                -1, &stmt, nil
            ) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW &&
                sqlite3_column_int(stmt, 0) == 1
        }
    }

    func beginLocalPhotoInventoryBootstrap() -> Bool {
        connection.ensureInitialized()
        return connection.dbQueue.sync {
            guard connection.beginTransaction() else { return false }
            guard sqlite3_exec(
                connection.db,
                "INSERT OR REPLACE INTO local_photo_inventory_state(id, is_ready) VALUES (1, 0);"
                    + "DELETE FROM local_photo_assets;",
                nil, nil, nil
            ) == SQLITE_OK, connection.commitTransaction() else {
                connection.rollbackTransaction()
                return false
            }
            return true
        }
    }

    /// Small committed windows, bounded native PhotoKit allocations and
    /// no massive in-memory PHAsset array during the one-time upgrade.
    func appendLocalPhotoInventoryBatch(
        _ entries: [(identifier: String, isHidden: Bool, isBurstFrame: Bool)]
    ) -> Bool {
        guard !entries.isEmpty else { return true }
        connection.ensureInitialized()
        return connection.dbQueue.sync {
            guard connection.beginTransaction() else { return false }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                connection.db,
                "INSERT OR REPLACE INTO local_photo_assets(asset_id, is_hidden, is_burst_frame) VALUES (?, ?, ?);",
                -1, &stmt, nil
            ) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                connection.rollbackTransaction()
                return false
            }
            defer { sqlite3_finalize(stmt) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for entry in entries {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                guard sqlite3_bind_text(
                    stmt, 1, (entry.identifier as NSString).utf8String, -1, transient
                ) == SQLITE_OK,
                    sqlite3_bind_int(stmt, 2, entry.isHidden ? 1 : 0) == SQLITE_OK,
                    sqlite3_bind_int(stmt, 3, entry.isBurstFrame ? 1 : 0) == SQLITE_OK,
                    sqlite3_step(stmt) == SQLITE_DONE else {
                    connection.rollbackTransaction()
                    return false
                }
            }
            guard connection.commitTransaction() else {
                connection.rollbackTransaction()
                return false
            }
            return true
        }
    }

    /// Called if journal replay fails: a partially reconciled inventory must
    /// never be treated as a complete membership snapshot.
    @discardableResult
    func invalidateLocalPhotoInventory() -> Bool {
        connection.ensureInitialized()
        return connection.dbQueue.sync {
            sqlite3_exec(
                connection.db,
                "UPDATE local_photo_inventory_state SET is_ready = 0 WHERE id = 1;",
                nil, nil, nil
            ) == SQLITE_OK
        }
    }


    /// Commit a lightweight first-time inventory together with its PhotoKit
    /// start-of-scan token. Keep old hashes/receipts until verified.
    func commitInitialForegroundPhotoBootstrap(tokenData: Data) -> Bool {
        connection.ensureInitialized()
        return connection.dbQueue.sync {
            guard connection.beginTransaction() else { return false }
            var committed = false
            defer { if !committed { connection.rollbackTransaction() } }
            // Pending work is read in ID order and deleted in batches as it
            // completes. Storing it in that order keeps each delete on a few
            // neighboring pages instead of rewriting pages all over the table.
            let missing = """
                INSERT OR IGNORE INTO foreground_photo_pending_assets(asset_id)
                SELECT a.asset_id FROM local_photo_assets a WHERE a.is_hidden = 0
                  AND NOT EXISTS (SELECT 1 FROM hash_cache h WHERE h.asset_id = a.asset_id)
                ORDER BY a.asset_id;
                """
            guard sqlite3_exec(connection.db, missing, nil, nil, nil) == SQLITE_OK else { return false }

            // On a FIRST checkpoint, PhotoKit history cannot describe prior
            // deletions or edits. Full inventory (including hidden assets)
            // is authoritative for missing IDs; prune stale persisted records
            // atomically before the new cursor becomes visible.
            let absent = "asset_id NOT IN (SELECT asset_id FROM local_photo_assets)"
            for table in ["hash_cache", "uploaded_assets", "foreground_photo_pending_assets",
                          "background_upload_queue"] {
                guard sqlite3_exec(connection.db, "DELETE FROM \(table) WHERE \(absent);",
                                   nil, nil, nil) == SQLITE_OK else { return false }
            }
            guard sqlite3_exec(connection.db, """
                DELETE FROM upload_jobs WHERE \(absent) AND status IN ('pending', 'failed');
                """, nil, nil, nil) == SQLITE_OK else { return false }

            // Previously versioned hashes may have changed before the
            // new token was taken. They must be compared against current
            // PhotoKit version evidence, not accepted based on old receipts.
            // Rows missing a date or a version (legacy rows, or Immich imports
            // carrying only an adjustment version) are compared by the
            // version backfill instead: per-asset pending verification of a
            // whole imported library is far slower than that batched check.
            guard sqlite3_exec(connection.db, """
                INSERT OR IGNORE INTO foreground_photo_pending_assets(asset_id)
                SELECT h.asset_id FROM hash_cache AS h
                JOIN local_photo_assets AS a ON a.asset_id = h.asset_id
                WHERE a.is_hidden = 0
                  AND h.asset_adjustment_version IS NOT NULL
                  AND h.asset_modification_date IS NOT NULL
                ORDER BY h.asset_id;
                """, nil, nil, nil) == SQLITE_OK else { return false }

            var token: OpaquePointer?
            guard sqlite3_prepare_v2(connection.db,
                  "INSERT OR REPLACE INTO foreground_photo_change_state(id, token_data) VALUES (1, ?);",
                  -1, &token, nil) == SQLITE_OK else {
                sqlite3_finalize(token)
                return false
            }
            defer { sqlite3_finalize(token) }
            let bound = tokenData.withUnsafeBytes { bytes in
                sqlite3_bind_blob(token, 1, bytes.baseAddress, Int32(bytes.count),
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard bound == SQLITE_OK, sqlite3_step(token) == SQLITE_DONE,
                  sqlite3_exec(connection.db,
                      "INSERT OR REPLACE INTO local_photo_inventory_state(id, is_ready) VALUES (1, 1);",
                      nil, nil, nil) == SQLITE_OK,
                  connection.commitTransaction() else { return false }
            committed = true
            return true
        }
    }

    func finishLocalPhotoInventoryBootstrap() -> Bool {
        connection.ensureInitialized()
        return connection.dbQueue.sync {
            guard connection.beginTransaction() else { return false }
            guard sqlite3_exec(
                connection.db,
                "UPDATE local_photo_inventory_state SET is_ready = 1 WHERE id = 1;",
                nil, nil, nil
            ) == SQLITE_OK, connection.commitTransaction() else {
                connection.rollbackTransaction()
                return false
            }
            return true
        }
    }

    func countNotUploadedVisibleAssets() -> Int? {
        var count: Int?
        readNotUploadedVisibleAssets(selecting: "COUNT(*)") { count = Int(sqlite3_column_int64($0, 0)) }
        return count
    }

    /// Nil until the inventory of this device's photos is complete.
    func notUploadedVisibleAssets() -> [String]? {
        var identifiers: [String] = []
        let isComplete = readNotUploadedVisibleAssets(selecting: "a.asset_id") {
            if let identifier = sqlite3_column_text($0, 0) { identifiers.append(String(cString: identifier)) }
        }
        return isComplete ? identifiers : nil
    }

    /// Mirror getAllSyncStatusAsync: an unchecked hash with a server cache is
    /// pending; RAW pairs require both primary and RAW resources, and a Live
    /// Photo also needs its video. Receipts count as uploaded even when the
    /// hash cache has an older is_on_server value.
    /// Reads only assets the grid can display, so the badge matches the
    /// Not Uploaded gallery; non-representative burst frames are excluded.
    @discardableResult
    private func readNotUploadedVisibleAssets(selecting columns: String, row: (OpaquePointer?) -> Void) -> Bool {
        connection.ensureInitialized()
        return connection.dbQueue.sync {
            var ready: OpaquePointer?
            guard sqlite3_prepare_v2(
                connection.db, "SELECT is_ready FROM local_photo_inventory_state WHERE id = 1;",
                -1, &ready, nil
            ) == SQLITE_OK else {
                sqlite3_finalize(ready)
                return false
            }
            let isReady = sqlite3_step(ready) == SQLITE_ROW && sqlite3_column_int(ready, 0) == 1
            sqlite3_finalize(ready)
            guard isReady else { return false }

            let sql = """
                SELECT \(columns)
                FROM local_photo_assets a
                LEFT JOIN hash_cache h ON h.asset_id = a.asset_id
                WHERE a.is_hidden = 0 AND a.is_burst_frame = 0 AND (
                    h.asset_id IS NULL
                    OR (h.checked_at IS NULL AND EXISTS (
                        SELECT 1 FROM server_assets_cache LIMIT 1
                    ))
                    OR h.live_video_missing = 1
                    OR (COALESCE(h.has_raw, 0) = 1 AND (
                        (COALESCE(h.is_on_server, 0) != 1 AND NOT EXISTS (
                            SELECT 1 FROM uploaded_assets u
                            WHERE u.asset_id = a.asset_id AND u.resource_type != 'raw'
                        ))
                        OR (COALESCE(h.raw_on_server, 0) != 1 AND NOT EXISTS (
                            SELECT 1 FROM uploaded_assets u
                            WHERE u.asset_id = a.asset_id AND u.resource_type = 'raw'
                        ))
                    ))
                    OR (COALESCE(h.has_raw, 0) != 1 AND COALESCE(h.is_on_server, 0) != 1 AND NOT EXISTS (
                        SELECT 1 FROM uploaded_assets u WHERE u.asset_id = a.asset_id
                    ))
                );
                """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            var result = sqlite3_prepare_v2(connection.db, sql, -1, &stmt, nil)
            if result == SQLITE_OK { result = sqlite3_step(stmt) }
            while result == SQLITE_ROW {
                row(stmt)
                result = sqlite3_step(stmt)
            }
            guard result == SQLITE_DONE else {
                logWarning("Local PhotoKit inventory query failed", category: .database)
                return false
            }
            return true
        }
    }

    // MARK: - Statistics
    
    func getHashCacheStatsAsync(completion: @escaping (Int, Int, Int) -> Void) {
        connection.dbQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(0, 0, 0) }
                return
            }
            
            var total = 0
            var checked = 0
            var onServer = 0
            var statement: OpaquePointer?
            
            let totalSql = "SELECT COUNT(*) FROM hash_cache;"
            if sqlite3_prepare_v2(self.connection.db, totalSql, -1, &statement, nil) == SQLITE_OK {
                if sqlite3_step(statement) == SQLITE_ROW {
                    total = Int(sqlite3_column_int(statement, 0))
                }
            }
            sqlite3_finalize(statement)
            
            let checkedSql = "SELECT COUNT(*) FROM hash_cache WHERE checked_at IS NOT NULL;"
            if sqlite3_prepare_v2(self.connection.db, checkedSql, -1, &statement, nil) == SQLITE_OK {
                if sqlite3_step(statement) == SQLITE_ROW {
                    checked = Int(sqlite3_column_int(statement, 0))
                }
            }
            sqlite3_finalize(statement)
            
            let onServerSql = "SELECT COUNT(*) FROM hash_cache WHERE is_on_server = 1;"
            if sqlite3_prepare_v2(self.connection.db, onServerSql, -1, &statement, nil) == SQLITE_OK {
                if sqlite3_step(statement) == SQLITE_ROW {
                    onServer = Int(sqlite3_column_int(statement, 0))
                }
            }
            sqlite3_finalize(statement)
            
            DispatchQueue.main.async {
                completion(total, checked, onServer)
            }
        }
    }
    
    // MARK: - Foreground PhotoKit Persistent Changes

    /// Separate from the extension's `change_tokens`. Either process advances
    /// both cursors only while they are in lockstep; see `PhotoChangeJournal`.
    func loadForegroundPhotoToken() -> Data? {
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return nil }
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(
                self.connection.db,
                "SELECT token_data FROM foreground_photo_change_state WHERE id = 1;",
                -1, &statement, nil
            ) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW,
                  let bytes = sqlite3_column_blob(statement, 0) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        }
    }

    /// The upload extension's PhotoKit cursor, read only to detect lockstep.
    func loadBackgroundPhotoToken() -> Data? {
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return nil }
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(
                self.connection.db,
                "SELECT token_data FROM change_tokens WHERE id = 1;",
                -1, &statement, nil
            ) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW,
                  let bytes = sqlite3_column_blob(statement, 0) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        }
    }

    /// Atomically store the cursor and the work it represents. The first pass
    /// records an entire hidden-inclusive snapshot; later calls apply only
    /// PhotoKit's changed IDs. A crash can replay work but cannot skip it.
    @discardableResult
    func applyForegroundPhotoChanges(
        snapshots: [PhotoAssetSnapshot],
        pendingIdentifiers: Set<String>,
        deletedIdentifiers: Set<String>,
        tokenData: Data,
        bootstrap: Bool
    ) -> Bool {
        if case .committed = commitForegroundPhotoChanges(
            snapshots: snapshots,
            pendingIdentifiers: pendingIdentifiers,
            deletedIdentifiers: deletedIdentifiers,
            tokenData: tokenData,
            mode: bootstrap ? .bootstrap : .delta(journal: nil)
        ) {
            return true
        }
        return false
    }

    /// Commits one coalesced PhotoKit journal window from `expectedTokenData` to
    /// `tokenData`. Returns `.cursorMoved` when the extension already advanced
    /// the foreground cursor; the caller restarts from the stored token. While
    /// both cursors are in lockstep the window also applies the extension's
    /// effects and advances `change_tokens`, so the extension skips the range.
    func commitForegroundPhotoJournalWindow(
        range: PhotoChangeJournalRange,
        snapshots: [PhotoAssetSnapshot],
        expectedTokenData: Data,
        tokenData: Data
    ) -> ForegroundPhotoCommitResult {
        commitForegroundPhotoChanges(
            snapshots: snapshots,
            pendingIdentifiers: range.affectedIdentifiers,
            deletedIdentifiers: range.deletedIdentifiers,
            tokenData: tokenData,
            mode: .delta(journal: (range, expectedTokenData))
        )
    }

    /// Rebuilds foreground state from a full snapshot and adopts the extension's
    /// cursor bytes verbatim. The snapshot is taken after `backgroundTokenData`
    /// was written, so replaying from it is redundant but never skips work.
    /// Fails with `.cursorMoved` if the extension advanced in the meantime.
    func realignForegroundPhotoChanges(
        snapshots: [PhotoAssetSnapshot],
        pendingIdentifiers: Set<String>,
        backgroundTokenData: Data
    ) -> ForegroundPhotoCommitResult {
        commitForegroundPhotoChanges(
            snapshots: snapshots,
            pendingIdentifiers: pendingIdentifiers,
            deletedIdentifiers: [],
            tokenData: backgroundTokenData,
            mode: .realign
        )
    }

    private enum ForegroundPhotoCommitMode {
        case bootstrap
        case realign
        /// `journal` is nil only for callers that own the cursor outright.
        case delta(journal: (range: PhotoChangeJournalRange, expectedTokenData: Data)?)
    }

    private func commitForegroundPhotoChanges(
        snapshots: [PhotoAssetSnapshot],
        pendingIdentifiers: Set<String>,
        deletedIdentifiers: Set<String>,
        tokenData: Data,
        mode: ForegroundPhotoCommitMode
    ) -> ForegroundPhotoCommitResult {
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return .failed }
            guard let db = self.connection.db else { return .failed }
            // IMMEDIATE: the cursor comparison below must not be invalidated by
            // a write from the extension before this transaction writes.
            guard self.connection.beginImmediateTransaction() else { return .failed }
            var committed = false
            defer { if !committed { self.connection.rollbackTransaction() } }

            func execute(_ sql: String) -> Bool {
                sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
            }

            func runIDs(_ sql: String, _ ids: Set<String>) -> Bool {
                guard !ids.isEmpty else { return true }
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                    sqlite3_finalize(statement)
                    return false
                }
                defer { sqlite3_finalize(statement) }
                for id in ids {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    guard sqlite3_bind_text(statement, 1, (id as NSString).utf8String, -1, nil) == SQLITE_OK,
                          sqlite3_step(statement) == SQLITE_DONE else { return false }
                }
                return true
            }

            var advanceBackgroundCursor = false
            switch mode {
            case .bootstrap:
                break
            case .realign:
                guard let cursors = PhotoChangeJournal.readCursors(db: db) else { return .failed }
                guard cursors.background == tokenData else { return .cursorMoved }
            case .delta(let journal):
                if let journal {
                    guard let cursors = PhotoChangeJournal.readCursors(db: db) else { return .failed }
                    guard cursors.foreground == journal.expectedTokenData else { return .cursorMoved }
                    // The extension never advances past an update it cannot
                    // version; such a window advances only the foreground cursor.
                    advanceBackgroundCursor = cursors.inLockstep(at: journal.expectedTokenData)
                        && journal.range.hasVersionEvidenceForEveryUpdate
                }
            }

            var backgroundSummary: PhotoAssetChangeCommitSummary?
            var counters: ForegroundPhotoEffectCounters?
            var snapshotDetails: [String] = []

            switch mode {
            case .bootstrap, .realign:
                // Reconcile old hashes/receipts/queue entries using the
                // authoritative full-library snapshot (including hidden assets).
                // The token is sampled BEFORE enumerating, so later changes replay.
                guard execute("""
                    CREATE TEMP TABLE IF NOT EXISTS foreground_snapshot (
                        asset_id TEXT PRIMARY KEY,
                        is_hidden INTEGER,
                        is_burst_frame INTEGER,
                        modified_at REAL,
                        adjustment_version TEXT
                    );
                    """),
                      execute("DELETE FROM foreground_snapshot;") else { return .failed }

                var insert: OpaquePointer?
                guard sqlite3_prepare_v2(db,
                    "INSERT INTO foreground_snapshot(asset_id, is_hidden, is_burst_frame, modified_at, adjustment_version) VALUES (?, ?, ?, ?, ?);",
                    -1, &insert, nil
                ) == SQLITE_OK else {
                    sqlite3_finalize(insert)
                    return .failed
                }
                var insertOK = true
                for snapshot in snapshots {
                    sqlite3_reset(insert)
                    sqlite3_clear_bindings(insert)
                    sqlite3_bind_text(insert, 1, (snapshot.localIdentifier as NSString).utf8String, -1, nil)
                    sqlite3_bind_int(insert, 2, snapshot.isHidden ? 1 : 0)
                    sqlite3_bind_int(insert, 3, snapshot.isBurstFrame ? 1 : 0)
                    if let date = snapshot.modificationDate {
                        sqlite3_bind_double(insert, 4, date.timeIntervalSince1970)
                    } else {
                        sqlite3_bind_null(insert, 4)
                    }
                    if let adjustmentVersion = snapshot.adjustmentVersion {
                        sqlite3_bind_text(insert, 5, (adjustmentVersion as NSString).utf8String, -1, nil)
                    } else {
                        sqlite3_bind_null(insert, 5)
                    }
                    if sqlite3_step(insert) != SQLITE_DONE {
                        insertOK = false
                        break
                    }
                }
                sqlite3_finalize(insert)
                guard insertOK else { return .failed }

                // Compare adjustment versions only on visible assets. Hidden items
                // are retained (not rehashed) until they become visible.
                let modifiedQuery = """
                    SELECT h.asset_id FROM hash_cache h
                    JOIN foreground_snapshot s ON s.asset_id = h.asset_id
                    WHERE s.is_hidden = 0
                      AND s.adjustment_version IS NOT NULL
                      AND (
                        (h.asset_adjustment_version IS NOT NULL AND
                         s.adjustment_version != h.asset_adjustment_version)
                        OR (h.asset_adjustment_version IS NULL AND
                            h.asset_modification_date IS NOT NULL AND
                            s.modified_at IS NOT NULL AND
                            h.asset_modification_date != s.modified_at)
                      );
                    """
                var query: OpaquePointer?
                guard sqlite3_prepare_v2(db, modifiedQuery, -1, &query, nil) == SQLITE_OK else {
                    sqlite3_finalize(query)
                    return .failed
                }
                var modified = Set<String>()
                var queryOK = true
                while true {
                    let result = sqlite3_step(query)
                    if result == SQLITE_ROW {
                        if let ptr = sqlite3_column_text(query, 0) {
                            modified.insert(String(cString: ptr))
                        }
                    } else if result == SQLITE_DONE { break }
                    else { queryOK = false; break }
                }
                sqlite3_finalize(query)
                guard queryOK else { return .failed }
                // Legacy/imported hashes without an adjustment version cannot prove
                // that current resources match. Invalidate them so the next
                // hash records trusted version evidence.
                guard runIDs("DELETE FROM hash_cache WHERE asset_id = ?;", modified),
                      runIDs("DELETE FROM uploaded_assets WHERE asset_id = ?;", modified) else {
                    return .failed
                }

                let missingFromSnapshot =
                    "asset_id NOT IN (SELECT asset_id FROM foreground_snapshot)"
                guard execute("DELETE FROM hash_cache WHERE \(missingFromSnapshot);"),
                      execute("DELETE FROM uploaded_assets WHERE \(missingFromSnapshot);"),
                      execute("DELETE FROM foreground_photo_pending_assets WHERE \(missingFromSnapshot);"),
                      execute("DELETE FROM background_upload_queue WHERE \(missingFromSnapshot);"),
                      execute("""
                        DELETE FROM upload_jobs WHERE \(missingFromSnapshot)
                        AND status IN ('pending', 'failed');
                        """),
                      execute("""
                        DELETE FROM foreground_photo_pending_assets
                        WHERE asset_id IN
                          (SELECT asset_id FROM foreground_snapshot WHERE is_hidden = 1);
                        """),
                      execute("""
                        INSERT OR IGNORE INTO foreground_photo_pending_assets(asset_id)
                        SELECT asset_id FROM foreground_snapshot WHERE is_hidden = 0;
                        """),
                      execute("""
                        DELETE FROM foreground_photo_pending_assets
                        WHERE asset_id IN (
                            SELECT s.asset_id
                            FROM foreground_snapshot AS s
                            JOIN hash_cache AS h ON h.asset_id = s.asset_id
                            WHERE s.is_hidden = 0
                              AND s.adjustment_version IS NOT NULL
                              AND (
                                  s.adjustment_version = h.asset_adjustment_version
                                  OR (h.asset_adjustment_version IS NULL AND
                                      (h.asset_modification_date IS NULL OR
                                       h.asset_modification_date = s.modified_at))
                              )
                        );
                        """),
                      // Inventory and foreground PhotoKit cursor commit atomically.
                      execute("DELETE FROM local_photo_assets;"),
                      execute("""
                        INSERT INTO local_photo_assets(asset_id, is_hidden, is_burst_frame)
                        SELECT asset_id, is_hidden, is_burst_frame FROM foreground_snapshot;
                        """),
                      execute("""
                        INSERT OR REPLACE INTO local_photo_inventory_state(id, is_ready)
                        VALUES (1, 1);
                        """) else { return .failed }

            case .delta(let journal):
                if advanceBackgroundCursor, let journal {
                    // Background effects first: their version invalidation is
                    // what the foreground comparison below must observe. A
                    // failure there must not cost the foreground its own window:
                    // undo it and leave the extension cursor for the extension.
                    guard execute("SAVEPOINT background_effects;") else { return .failed }
                    if let summary = PhotoChangeJournal.applyBackgroundEffects(db: db, range: journal.range) {
                        backgroundSummary = summary
                        guard execute("RELEASE background_effects;") else { return .failed }
                    } else {
                        guard execute("ROLLBACK TO background_effects;"),
                              execute("RELEASE background_effects;") else { return .failed }
                        advanceBackgroundCursor = false
                        logWarning("Foreground PhotoKit window could not apply extension effects; advancing only the foreground cursor", category: .hash)
                    }
                }
                let states = snapshots.map {
                    PhotoAssetChangeState(
                        localIdentifier: $0.localIdentifier,
                        isHidden: $0.isHidden,
                        isBurstFrame: $0.isBurstFrame,
                        modificationDate: $0.modificationDate,
                        adjustmentVersion: $0.adjustmentVersion
                    )
                }
                guard let applied = PhotoChangeJournal.applyForegroundEffects(
                    db: db,
                    states: states,
                    pendingIdentifiers: pendingIdentifiers,
                    deletedIdentifiers: deletedIdentifiers,
                    visitVisibleState: { index, storedDate in
                        guard snapshotDetails.count < PhotoAssetSnapshot.diagnosticDetailLimit else { return }
                        snapshotDetails.append(snapshots[index].diagnosticSummary(storedModificationDate: storedDate))
                    }
                ) else { return .failed }
                counters = applied
            }

            guard PhotoChangeJournal.writeForegroundCursor(db: db, tokenData: tokenData),
                  !advanceBackgroundCursor || PhotoChangeJournal.writeBackgroundCursor(db: db, tokenData: tokenData),
                  self.connection.commitTransaction() else { return .failed }
            committed = true
            if let counters, !snapshots.isEmpty {
                logDebug(
                    "Foreground PhotoKit cache reconciliation: snapshots=\(snapshots.count), cachedUnchanged=\(counters.unchangedCached), noCache=\(counters.missingCache), invalidatedAdjustmentVersion=\(counters.invalidatedAdjustmentVersion), missingAdjustmentVersion=\(counters.missingAdjustmentVersion), adjustmentVersionUnknown=\(counters.unknownAdjustmentVersion), currentDateUnknown=\(counters.missingCurrentDate)",
                    category: .hash
                )
                for detail in snapshotDetails {
                    logDebug(detail, category: .hash)
                }
                for detail in counters.cacheDetails {
                    logDebug(detail, category: .hash)
                }
            }
            if let backgroundSummary {
                logDebug(
                    "Foreground PhotoKit window advanced background cursor: retained=\(backgroundSummary.retainedVersions), invalidated=\(backgroundSummary.invalidatedVersions)",
                    category: .hash
                )
            }
            return .committed(advancedBackgroundCursor: advanceBackgroundCursor)
        }
    }

    /// Fast-path pending items already known to be visible and not backed by a
    /// hash or upload receipt. These IDs still need hashing, but repeating a
    /// PhotoKit resource lookup cannot invalidate any existing evidence.
    ///
    /// A cached hash/receipt (or unknown inventory membership) always requires
    /// PhotoKit verification: iCloud may restore an asset without producing a
    /// new persistent-change event.
    /// Only call after the local inventory checkpoint is ready.
    func classifyForegroundPendingIdentifiers() -> (
        visibleWithoutEvidence: [String],
        hidden: Set<String>,
        needsPhotoKit: [String]
    )? {
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return nil }
            let sql = """
                SELECT p.asset_id, i.is_hidden,
                       EXISTS(SELECT 1 FROM hash_cache h WHERE h.asset_id = p.asset_id),
                       EXISTS(SELECT 1 FROM uploaded_assets u WHERE u.asset_id = p.asset_id)
                FROM foreground_photo_pending_assets p
                LEFT JOIN local_photo_assets i ON i.asset_id = p.asset_id
                ORDER BY p.asset_id;
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                logWarning("Could not classify foreground pending assets; falling back to PhotoKit", category: .database)
                return nil
            }
            defer { sqlite3_finalize(statement) }
            var visibleWithoutEvidence = [String]()
            var hidden = Set<String>()
            var needsPhotoKit = [String]()
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                if let pointer = sqlite3_column_text(statement, 0) {
                    let identifier = String(cString: pointer)
                    if sqlite3_column_type(statement, 1) == SQLITE_NULL {
                        needsPhotoKit.append(identifier)
                    } else if sqlite3_column_int(statement, 1) != 0 {
                        hidden.insert(identifier)
                    } else if sqlite3_column_int(statement, 2) != 0 ||
                              sqlite3_column_int(statement, 3) != 0 {
                        needsPhotoKit.append(identifier)
                    } else {
                        visibleWithoutEvidence.append(identifier)
                    }
                }
                status = sqlite3_step(statement)
            }
            guard status == SQLITE_DONE else {
                logWarning("Foreground pending classification failed; falling back to PhotoKit", category: .database)
                return nil
            }
            return (visibleWithoutEvidence, hidden, needsPhotoKit)
        }
    }

    /// Drain completed work but keep unfinished identifiers durable across
    /// app termination, hash cancellations, network failures, and launch races.
    func getPendingForegroundPhotoIdentifiers() -> [String] {
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self else { return [] }
            let db = self.connection.db
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(
                db, "SELECT asset_id FROM foreground_photo_pending_assets;", -1, &statement, nil
            ) == SQLITE_OK else { return [] }
            var identifiers: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                if let id = sqlite3_column_text(statement, 0) {
                    identifiers.append(String(cString: id))
                }
            }
            return identifiers
        }
    }

    /// Reconciles pending foreground IDs after PhotoKit resources become available
    /// again without requiring another persistent-change notification.
    @discardableResult
    func reconcileForegroundPendingAssets(snapshots: [PhotoAssetSnapshot]) -> Set<String> {
        guard !snapshots.isEmpty else { return [] }
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self, self.connection.beginTransaction() else {
                return Set(snapshots.map(\.localIdentifier))
            }
            var committed = false
            defer { if !committed { self.connection.rollbackTransaction() } }

            var lookup: OpaquePointer?
            var update: OpaquePointer?
            var receiptLookup: OpaquePointer?
            var inventoryUpsert: OpaquePointer?
            guard sqlite3_prepare_v2(
                self.connection.db,
                "INSERT INTO local_photo_assets(asset_id, is_hidden, is_burst_frame) VALUES (?, 0, ?) "
                  + "ON CONFLICT(asset_id) DO UPDATE SET is_hidden = 0, is_burst_frame = excluded.is_burst_frame;",
                -1, &inventoryUpsert, nil
            ) == SQLITE_OK,
            sqlite3_prepare_v2(
                self.connection.db,
                "SELECT asset_adjustment_version, asset_modification_date FROM hash_cache WHERE asset_id = ? LIMIT 1;",
                -1, &lookup, nil
            ) == SQLITE_OK,
            sqlite3_prepare_v2(
                self.connection.db,
                "UPDATE hash_cache SET asset_modification_date = ?, asset_adjustment_version = ? WHERE asset_id = ?;",
                -1, &update, nil
            ) == SQLITE_OK,
            sqlite3_prepare_v2(
                self.connection.db,
                "SELECT COUNT(*), SUM(CASE WHEN asset_adjustment_version = ? THEN 1 ELSE 0 END) FROM uploaded_assets WHERE asset_id = ?;",
                -1, &receiptLookup, nil
            ) == SQLITE_OK else {
                sqlite3_finalize(lookup)
                sqlite3_finalize(update)
                sqlite3_finalize(receiptLookup)
                sqlite3_finalize(inventoryUpsert)
                return Set(snapshots.map(\.localIdentifier))
            }
            defer {
                sqlite3_finalize(lookup)
                sqlite3_finalize(update)
                sqlite3_finalize(receiptLookup)
                sqlite3_finalize(inventoryUpsert)
            }

            func execute(_ sql: String, _ assetId: String) -> Bool {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                    sqlite3_finalize(statement)
                    return false
                }
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_text(statement, 1, (assetId as NSString).utf8String, -1, nil)
                return sqlite3_step(statement) == SQLITE_DONE
            }

            func hasCurrentReceipt(assetId: String, adjustmentVersion: String) -> Bool {
                sqlite3_reset(receiptLookup)
                sqlite3_clear_bindings(receiptLookup)
                sqlite3_bind_text(receiptLookup, 1, (adjustmentVersion as NSString).utf8String, -1, nil)
                sqlite3_bind_text(receiptLookup, 2, (assetId as NSString).utf8String, -1, nil)
                guard sqlite3_step(receiptLookup) == SQLITE_ROW else { return false }
                let receiptCount = Int(sqlite3_column_int(receiptLookup, 0))
                let matchingCount = Int(sqlite3_column_int(receiptLookup, 1))
                return receiptCount > 0 && matchingCount == receiptCount
            }

            var retained = Set<String>()
            for snapshot in snapshots where !snapshot.isHidden {
                // Previously unresolved PhotoKit IDs can appear after their
                // change token was already committed. Update membership in the
                // SAME transaction as pending/hash reconciliation, even when
                // the snapshot has no adjustment version.
                sqlite3_reset(inventoryUpsert)
                sqlite3_clear_bindings(inventoryUpsert)
                sqlite3_bind_text(
                    inventoryUpsert, 1,
                    (snapshot.localIdentifier as NSString).utf8String, -1,
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                )
                sqlite3_bind_int(inventoryUpsert, 2, snapshot.isBurstFrame ? 1 : 0)
                guard sqlite3_step(inventoryUpsert) == SQLITE_DONE else {
                    return Set(snapshots.map(\.localIdentifier))
                }
                guard let currentAdjustmentVersion = snapshot.adjustmentVersion else {
                    retained.insert(snapshot.localIdentifier)
                    continue
                }

                sqlite3_reset(lookup)
                sqlite3_clear_bindings(lookup)
                sqlite3_bind_text(lookup, 1, (snapshot.localIdentifier as NSString).utf8String, -1, nil)
                let result = sqlite3_step(lookup)
                guard result == SQLITE_ROW || result == SQLITE_DONE else {
                    return Set(snapshots.map(\.localIdentifier))
                }
                let hasHashCacheRow = result == SQLITE_ROW
                let storedAdjustmentVersion: String? = hasHashCacheRow
                    ? sqlite3_column_text(lookup, 0).map { String(cString: $0) }
                    : nil

                let storedDate = hasHashCacheRow && sqlite3_column_type(lookup, 1) != SQLITE_NULL
                    ? Date(timeIntervalSince1970: sqlite3_column_double(lookup, 1)) : nil
                let legacyMatch = hasHashCacheRow && storedAdjustmentVersion == nil &&
                    storedDate != nil && storedDate == snapshot.modificationDate
                if storedAdjustmentVersion == currentAdjustmentVersion || legacyMatch {
                    sqlite3_reset(update)
                    sqlite3_clear_bindings(update)
                    if let date = snapshot.modificationDate {
                        sqlite3_bind_double(update, 1, date.timeIntervalSince1970)
                    } else {
                        sqlite3_bind_null(update, 1)
                    }
                    sqlite3_bind_text(update, 2, (currentAdjustmentVersion as NSString).utf8String, -1, nil)
                    sqlite3_bind_text(update, 3, (snapshot.localIdentifier as NSString).utf8String, -1, nil)
                    guard sqlite3_step(update) == SQLITE_DONE,
                          execute(
                              "DELETE FROM foreground_photo_pending_assets WHERE asset_id = ?;",
                              snapshot.localIdentifier
                          ) else {
                        return Set(snapshots.map(\.localIdentifier))
                    }
                } else {
                    retained.insert(snapshot.localIdentifier)
                    let hasCurrentReceipt = hasCurrentReceipt(
                        assetId: snapshot.localIdentifier,
                        adjustmentVersion: currentAdjustmentVersion
                    )
                    if hasCurrentReceipt {
                        // A current background receipt is trusted even when
                        // foreground hash cache is absent. A legacy hash row
                        // without an adjustment version is different: remove that
                        // unverified hash while preserving the receipt.
                        if hasHashCacheRow,
                           !execute(
                               "DELETE FROM hash_cache WHERE asset_id = ?;",
                               snapshot.localIdentifier
                           ) {
                            return Set(snapshots.map(\.localIdentifier))
                        }
                        continue
                    }
                    guard execute(
                        "DELETE FROM hash_cache WHERE asset_id = ?;",
                        snapshot.localIdentifier
                    ), execute(
                        "DELETE FROM uploaded_assets WHERE asset_id = ?;",
                        snapshot.localIdentifier
                    ) else {
                        return Set(snapshots.map(\.localIdentifier))
                    }
                }
            }

            guard self.connection.commitTransaction() else {
                self.connection.rollbackTransaction()
                return Set(snapshots.map(\.localIdentifier))
            }
            committed = true
            return retained
        }
    }

    /// Hidden assets should not be hashed by the visible-library pipeline.
    /// Only explicit hidden PHAssets are acknowledged; temporarily absent
    /// local identifiers remain pending until PhotoKit can resolve them.
    @discardableResult
    func discardForegroundPendingIdentifiers(_ identifiers: Set<String>) -> Bool {
        guard !identifiers.isEmpty else { return true }
        connection.ensureInitialized()
        return connection.dbQueue.sync { [weak self] in
            guard let self, self.connection.beginTransaction() else { return false }
            var committed = false
            defer { if !committed { self.connection.rollbackTransaction() } }
            var hiddenUpsert: OpaquePointer?
            var pendingDelete: OpaquePointer?
            guard sqlite3_prepare_v2(
                self.connection.db,
                "INSERT INTO local_photo_assets(asset_id, is_hidden) VALUES (?, 1) "
                  + "ON CONFLICT(asset_id) DO UPDATE SET is_hidden = 1;",
                -1, &hiddenUpsert, nil
            ) == SQLITE_OK,
            sqlite3_prepare_v2(
                self.connection.db,
                "DELETE FROM foreground_photo_pending_assets WHERE asset_id = ?;",
                -1, &pendingDelete, nil
            ) == SQLITE_OK else {
                sqlite3_finalize(hiddenUpsert)
                sqlite3_finalize(pendingDelete)
                return false
            }
            defer {
                sqlite3_finalize(hiddenUpsert)
                sqlite3_finalize(pendingDelete)
            }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for id in identifiers {
                for statement in [hiddenUpsert, pendingDelete] {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    guard sqlite3_bind_text(
                        statement, 1, (id as NSString).utf8String, -1, transient
                    ) == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else {
                        logError("Failed to reconcile hidden foreground PhotoKit ID", category: .database)
                        return false
                    }
                }
            }
            guard self.connection.commitTransaction() else { return false }
            committed = true
            return true
        }
    }

    // MARK: - Modified Asset Invalidation

    /// Deletes hashes only when the PhotoKit adjustment version changed.
    /// Unknown or temporarily unavailable metadata never forces a rehash.
    func resetCacheForModifiedAssets(snapshots: [PhotoAssetSnapshot], pruneOrphans: Bool = false) {
        guard !snapshots.isEmpty || pruneOrphans else { return }

        connection.dbQueue.sync { [weak self] in
            guard let self = self else { return }
            self.resetCacheForModifiedAssetsInternal(snapshots: snapshots, pruneOrphans: pruneOrphans)
        }
    }

    private func resetCacheForModifiedAssetsInternal(snapshots: [PhotoAssetSnapshot], pruneOrphans: Bool) {
        // Fetch version metadata in one query. modificationDate is retained for
        // upload job version headers, but never decides hash invalidation.
        let sql = "SELECT asset_id, asset_modification_date, asset_adjustment_version FROM hash_cache;"
        var statement: OpaquePointer?
        var storedDates: [String: Date] = [:]
        var storedAdjustmentVersions: [String: String] = [:]
        var cachedIds: Set<String> = []

        if sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let idCString = sqlite3_column_text(statement, 0) {
                    let assetId = String(cString: idCString)
                    cachedIds.insert(assetId)
                    if sqlite3_column_type(statement, 1) != SQLITE_NULL {
                        storedDates[assetId] = Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))
                    }
                    if let adjustmentVersion = sqlite3_column_text(statement, 2) {
                        storedAdjustmentVersions[assetId] = String(cString: adjustmentVersion)
                    }
                }
            }
        }
        sqlite3_finalize(statement)

        // Only complete, hidden-inclusive snapshots may authorize deletion.
        // Query queue-only/receipt-only IDs too: a photo removed before hashing
        // must not leave a permanently retrying durable upload queue entry.
        var missingIds: Set<String> = []
        if pruneOrphans {
            var persistedIds = cachedIds
            for sql in [
                "SELECT asset_id FROM background_upload_queue;",
                "SELECT DISTINCT asset_id FROM uploaded_assets;"
            ] {
                var query: OpaquePointer?
                guard sqlite3_prepare_v2(connection.db, sql, -1, &query, nil) == SQLITE_OK else {
                    sqlite3_finalize(query)
                    logError("Could not enumerate cached PhotoKit identifiers", category: .database)
                    return
                }
                var failed = false
                while true {
                    let result = sqlite3_step(query)
                    if result == SQLITE_ROW {
                        if let id = sqlite3_column_text(query, 0) {
                            persistedIds.insert(String(cString: id))
                        }
                    } else if result == SQLITE_DONE {
                        break
                    } else {
                        failed = true
                        break
                    }
                }
                sqlite3_finalize(query)
                if failed {
                    logError("Could not finish cached PhotoKit identifier query", category: .database)
                    return
                }
            }
            missingIds = persistedIds.subtracting(Set(snapshots.map(\.localIdentifier)))
        }

        var modifiedIds = Set<String>()
        var baselineUpdates: [(assetId: String, modificationDate: Date?, adjustmentVersion: String)] = []
        for snapshot in snapshots {
            // Hidden assets appear here solely for deletion safety. Preserve
            // their previous hashes until they return to the visible pipeline.
            guard !snapshot.isHidden else { continue }
            guard cachedIds.contains(snapshot.localIdentifier) else { continue }
            guard let currentAdjustmentVersion = snapshot.adjustmentVersion else {
                // No current version (not requested or not resolvable).
                // Preserve the existing hash until evidence is available.
                continue
            }
            if let storedAdjustmentVersion = storedAdjustmentVersions[snapshot.localIdentifier] {
                if currentAdjustmentVersion != storedAdjustmentVersion {
                    modifiedIds.insert(snapshot.localIdentifier)
                } else {
                    baselineUpdates.append((snapshot.localIdentifier, snapshot.modificationDate, currentAdjustmentVersion))
                }
            } else if let oldDate = storedDates[snapshot.localIdentifier] {
                // Legacy row with a stored date: only an agreeing date proves
                // the hash still describes current resources.
                if let date = snapshot.modificationDate, oldDate == date {
                    baselineUpdates.append((snapshot.localIdentifier, date, currentAdjustmentVersion))
                } else {
                    modifiedIds.insert(snapshot.localIdentifier)
                }
            } else {
                // No version evidence at all (Immich import): stamp the
                // current baseline instead of deleting, mirroring the
                // version backfill rule. A later adjustment version mismatch
                // invalidates normally.
                baselineUpdates.append((snapshot.localIdentifier, snapshot.modificationDate, currentAdjustmentVersion))
            }
        }

        // A modified asset is re-enqueued by PhotoKit change tracking; deleting
        // its queue row here would lose that work. Only truly missing IDs can
        // have their durable queue and pending/failed jobs removed.
        let invalidatedIds = missingIds.union(modifiedIds)
        guard !invalidatedIds.isEmpty || !baselineUpdates.isEmpty else { return }

        guard connection.beginTransaction() else {
            logError("Could not begin PhotoKit orphan reconciliation transaction", category: .database)
            return
        }
        let mutations: [(String, Set<String>)] = [
            ("DELETE FROM hash_cache WHERE asset_id = ?;", invalidatedIds),
            ("DELETE FROM uploaded_assets WHERE asset_id = ?;", invalidatedIds),
            ("DELETE FROM background_upload_queue WHERE asset_id = ?;", missingIds),
            ("DELETE FROM upload_jobs WHERE asset_id = ? AND status IN ('pending', 'failed');", missingIds)
        ]
        for (sql, ids) in mutations where !ids.isEmpty {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection.db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                connection.rollbackTransaction()
                logError("Could not prepare PhotoKit orphan cleanup statement", category: .database)
                return
            }
            var failed = false
            for id in ids {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_text(statement, 1, (id as NSString).utf8String, -1, nil)
                if sqlite3_step(statement) != SQLITE_DONE {
                    failed = true
                    break
                }
            }
            sqlite3_finalize(statement)
            if failed {
                connection.rollbackTransaction()
                logError("PhotoKit orphan reconciliation rolled back after SQLite failure", category: .database)
                return
            }
        }
        if !baselineUpdates.isEmpty {
            var update: OpaquePointer?
            guard sqlite3_prepare_v2(
                connection.db,
                "UPDATE hash_cache SET asset_modification_date = ?, asset_adjustment_version = ? WHERE asset_id = ?;",
                -1,
                &update,
                nil
            ) == SQLITE_OK else {
                sqlite3_finalize(update)
                connection.rollbackTransaction()
                logError("Could not prepare PhotoKit version baseline statement", category: .database)
                return
            }
            var failed = false
            for baseline in baselineUpdates {
                sqlite3_reset(update)
                sqlite3_clear_bindings(update)
                if let date = baseline.modificationDate {
                    sqlite3_bind_double(update, 1, date.timeIntervalSince1970)
                } else {
                    sqlite3_bind_null(update, 1)
                }
                sqlite3_bind_text(update, 2, (baseline.adjustmentVersion as NSString).utf8String, -1, nil)
                sqlite3_bind_text(update, 3, (baseline.assetId as NSString).utf8String, -1, nil)
                if sqlite3_step(update) != SQLITE_DONE {
                    failed = true
                    break
                }
            }
            sqlite3_finalize(update)
            if failed {
                connection.rollbackTransaction()
                logError("PhotoKit version baseline rolled back after SQLite failure", category: .database)
                return
            }
        }
        guard connection.commitTransaction() else {
            connection.rollbackTransaction()
            logError("PhotoKit orphan reconciliation commit failed", category: .database)
            return
        }
        logInfo("Pruned \(missingIds.count) absent PhotoKit assets and invalidated \(modifiedIds.count) modified assets", category: .hash)
    }

    // MARK: - Orphan Record Cleanup
    
    func deleteHashCacheRecord(localIdentifier: String) {
        connection.dbQueue.async { [weak self] in
            guard let self = self else { return }
            
            let sql = "DELETE FROM hash_cache WHERE asset_id = ?;"
            var statement: OpaquePointer?
            
            if sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK {
                sqlite3_bind_text(statement, 1, (localIdentifier as NSString).utf8String, -1, nil)
                if sqlite3_step(statement) != SQLITE_DONE {
                    logError("[HashCacheRepository] Error deleting hash cache record: \(String(cString: sqlite3_errmsg(self.connection.db)))")
                }
            } else {
                logError("[HashCacheRepository] Error preparing delete statement: \(String(cString: sqlite3_errmsg(self.connection.db)))")
            }
            sqlite3_finalize(statement)
        }
    }
    
    func batchDeleteHashCacheRecords(localIdentifiers: [String]) {
        guard !localIdentifiers.isEmpty else { return }
        
        connection.dbQueue.async { [weak self] in
            guard let self = self else { return }
            
            let placeholders = localIdentifiers.map { _ in "?" }.joined(separator: ",")
            let sql = "DELETE FROM hash_cache WHERE asset_id IN (\(placeholders));"
            var statement: OpaquePointer?
            
            if sqlite3_prepare_v2(self.connection.db, sql, -1, &statement, nil) == SQLITE_OK {
                for (index, identifier) in localIdentifiers.enumerated() {
                    sqlite3_bind_text(statement, Int32(index + 1), (identifier as NSString).utf8String, -1, nil)
                }
                if sqlite3_step(statement) != SQLITE_DONE {
                    logError("[HashCacheRepository] Error batch deleting hash cache records: \(String(cString: sqlite3_errmsg(self.connection.db)))")
                }
            } else {
                logError("[HashCacheRepository] Error preparing batch delete statement: \(String(cString: sqlite3_errmsg(self.connection.db)))")
            }
            sqlite3_finalize(statement)
        }
    }
}

enum ForegroundPhotoCommitResult: Equatable {
    case committed(advancedBackgroundCursor: Bool)
    /// The extension advanced the cursor first; restart from the stored token.
    case cursorMoved
    case failed
}
