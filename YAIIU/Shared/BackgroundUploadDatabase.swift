import Foundation
import Photos
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// Same signal the Immich iOS app stores in local_asset_entity.adjustment_time.
// PhotoKit reports favorites, album membership, iCloud state and analysis as
// asset updates; only an adjustment change alters the media bytes we hash.
// Sharing the signal lets imported Immich checksums keep a comparable version.
enum PhotoAssetAdjustmentVersion {
    private static let adjustmentTimestampKey = "adjustmentTimestamp"
    static func make(for asset: PHAsset) -> String {
        // Private PhotoKit property. If a future iOS removes it, fall back to
        // modificationDate: more rehashing, but never a missed edit or a
        // PhotoKit cursor that cannot advance.
        guard asset.responds(to: NSSelectorFromString(adjustmentTimestampKey)) else {
            return make(modificationDateFallback: asset.modificationDate)
        }
        return make(adjustmentTimestamp: asset.value(forKey: adjustmentTimestampKey) as? Date)
    }

    /// Whole seconds, matching Immich's `Int64(timeIntervalSince1970)`.
    static func make(adjustmentTimestamp: Date?) -> String {
        guard let adjustmentTimestamp else { return "adj:none" }
        return "adj:\(Int64(adjustmentTimestamp.timeIntervalSince1970))"
    }

    struct AdjustmentTimestamp: Equatable {
        /// nil for an asset that was never edited.
        let date: Date?
    }

    /// The PhotoKit adjustment timestamp a version was built from, in the
    /// whole seconds Immich's `adjustmentTime` carries. nil for
    /// modification-date fallbacks, which Immich cannot represent.
    static func adjustmentTimestamp(of version: String) -> AdjustmentTimestamp? {
        guard version.hasPrefix("adj:") else { return nil }
        let value = version.dropFirst(4)
        if value == "none" { return AdjustmentTimestamp(date: nil) }
        return Int64(value).map { AdjustmentTimestamp(date: Date(timeIntervalSince1970: TimeInterval($0))) }
    }

    /// A proven version Immich can represent differs from the one the server
    /// states, so the server checksum cannot yet be reused after a reinstall.
    static func needsPublish(proven: String?, published: String?) -> Bool {
        guard isPublishable(proven) else { return false }
        return proven != published
    }

    /// Immich's adjustmentTime can state this version.
    static func isPublishable(_ version: String?) -> Bool {
        version.flatMap { adjustmentTimestamp(of: $0) } != nil
    }

    static func make(modificationDateFallback date: Date?) -> String {
        guard let date else { return "mod:none" }
        return "mod:\(date.timeIntervalSince1970)"
    }

    /// Immich (drift) stores ISO-8601 text and NULL for unedited assets.
    /// Returns nil when the value cannot be interpreted, leaving the row unversioned.
    static func make(immichAdjustmentTime text: String?) -> String? {
        guard let text else { return make(adjustmentTimestamp: nil) }
        // A full sync parses one value per asset; ISO8601DateFormatter clones
        // an ICU formatter per call, which costs seconds on device.
        switch parseISO8601WholeSeconds(text) {
        case .utc(let seconds):
            return "adj:\(seconds)"
        case .local(let wholeSeconds):
            // Dart writes a local DateTime without an offset; read it as device
            // time. A wrong zone only yields a version that never matches.
            return localISOFormatter.date(from: wholeSeconds).map { make(adjustmentTimestamp: $0) }
        case nil:
            return nil
        }
    }

    enum ParsedISO8601: Equatable {
        case utc(Int64)
        /// No zone designator: `yyyy-MM-ddTHH:mm:ss` with any fraction removed.
        case local(String)
    }

    /// `yyyy-MM-ddTHH:mm:ss`, an optional fraction (truncated, like Immich's
    /// whole seconds), then `Z`, `±HH:MM`, `±HHMM`, or nothing.
    static func parseISO8601WholeSeconds(_ text: String) -> ParsedISO8601? {
        let bytes = Array(text.utf8)
        func number(_ range: Range<Int>) -> Int? {
            guard range.upperBound <= bytes.count else { return nil }
            var value = 0
            for byte in bytes[range] {
                guard byte >= 48, byte <= 57 else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }
        guard bytes.count >= 19, bytes[4] == 45, bytes[7] == 45, bytes[10] == 84,
              bytes[13] == 58, bytes[16] == 58,
              let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
              let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
              (1...12).contains(month), (1...31).contains(day),
              hour < 24, minute < 60, second < 61
        else { return nil }

        var index = 19
        if index < bytes.count, bytes[index] == 46 {
            index += 1
            let fractionStart = index
            while index < bytes.count, bytes[index] >= 48, bytes[index] <= 57 { index += 1 }
            guard index > fractionStart else { return nil }
        }

        let offsetSeconds: Int
        if index == bytes.count {
            return .local(String(decoding: bytes[0..<19], as: UTF8.self))
        } else if bytes[index] == 90, index + 1 == bytes.count {
            offsetSeconds = 0
        } else if bytes[index] == 43 || bytes[index] == 45 {
            let sign = bytes[index] == 45 ? -1 : 1
            let rest = bytes.count - index - 1
            let offsetHour: Int?
            let offsetMinute: Int?
            if rest == 5, bytes[index + 3] == 58 {
                offsetHour = number(index + 1..<index + 3)
                offsetMinute = number(index + 4..<index + 6)
            } else if rest == 4 {
                offsetHour = number(index + 1..<index + 3)
                offsetMinute = number(index + 3..<index + 5)
            } else {
                return nil
            }
            guard let offsetHour, let offsetMinute, offsetHour < 24, offsetMinute < 60 else { return nil }
            offsetSeconds = sign * (offsetHour * 3600 + offsetMinute * 60)
        } else {
            return nil
        }

        // Days from 1970-01-01 in the proleptic Gregorian calendar.
        let shiftedYear = month <= 2 ? year - 1 : year
        let era = (shiftedYear >= 0 ? shiftedYear : shiftedYear - 399) / 400
        let yearOfEra = shiftedYear - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        let seconds = days * 86_400 + hour * 3600 + minute * 60 + second - offsetSeconds
        return .utc(Int64(seconds))
    }

    private static let localISOFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter
    }()
}

// Every burst frame is backed up, but default fetches return only each burst's
// representative. Every fetch outside the grid display must include all frames:
// a fetch that omits them treats their journal updates as unresolvable and
// their receipts and queue rows as orphaned.
extension PHFetchOptions {
    static func includingAllBurstAssets() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        return options
    }
}

extension PHAsset {
    /// Burst frames other than the representative, which the grid's default fetch omits.
    var isNonRepresentativeBurstFrame: Bool {
        burstIdentifier != nil && !representsBurst
    }
}

/// A photo or video of this device and what the local inventory stores about it.
struct LibraryPhoto {
    let identifier: String
    let isBurstFrame: Bool

    /// The newest additions to the library. Compare them with the database rather
    /// than with a date: a photo from another device of the same iCloud library
    /// keeps the time it was added there, however late it arrives here.
    static func lastAdded(limit: Int = 1_000) -> [LibraryPhoto] {
        let options = PHFetchOptions.includingAllBurstAssets()
        options.wantsIncrementalChangeDetails = false
        options.fetchLimit = limit
        // A picture that was only saved now can have been taken years ago.
        let key = if #available(iOS 26.0, *) { "addedDate" } else { "creationDate" }
        options.sortDescriptors = [NSSortDescriptor(key: key, ascending: false)]
        var photos: [LibraryPhoto] = []
        PHAsset.fetchAssets(with: options).enumerateObjects { asset, _, _ in
            guard asset.mediaType == .image || asset.mediaType == .video else { return }
            photos.append(LibraryPhoto(
                identifier: asset.localIdentifier, isBurstFrame: asset.isNonRepresentativeBurstFrame
            ))
        }
        return photos
    }
}

/// PhotoKit updated identifiers also include changes that do not modify media.
/// Reuse a cache entry only when both the stored and current versions are known.
enum PhotoAssetVersionPolicy {
    static func canReuseCachedHash(
        storedModificationTime: TimeInterval?,
        currentModificationDate: Date?
    ) -> Bool {
        guard let storedModificationTime, let currentModificationDate else { return false }
        // SQLite REAL preserves the original Double timestamp. Any change,
        // including one second or less, must be treated as a new version.
        return currentModificationDate.timeIntervalSince1970 == storedModificationTime
    }

    /// Bit-exact version for PhotoKit upload jobs: ISO8601 headers normally
    /// round to whole seconds and cannot safely identify subsecond edits.
    static func uploadVersionHeader(for date: Date?) -> String {
        guard let date else { return "unknown" }
        return String(date.timeIntervalSince1970.bitPattern)
    }

    static func matchesUploadVersion(_ header: String?, currentDate: Date?) -> Bool {
        // No PhotoKit modificationDate is a legitimate state. Match an
        // explicitly-created unknown-version job only while it stays unknown.
        if currentDate == nil { return header == "unknown" }
        guard let header, let recordedBits = UInt64(header),
              let currentDate else { return false }
        return recordedBits == currentDate.timeIntervalSince1970.bitPattern
    }
}

struct PhotoAssetChangeCommitSummary {
    let retainedVersions: Int
    let invalidatedVersions: Int
    let foregroundCandidatesQueued: Int
    let foregroundVerifiedSkipped: Int
    var advancedForegroundCursor = false
}

final class BackgroundUploadDatabase {
    
    static let shared = BackgroundUploadDatabase()
    
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.fawenyo.yaiiu.bgdb", qos: .utility)
    
    private init() {
        openDatabase()
    }

    #if DEBUG
    init(testingDatabasePath: String) {
        openDatabase(at: testingDatabasePath)
    }
    #endif

    deinit {
        if db != nil {
            sqlite3_close(db)
        }
    }
    
    // MARK: - Database Setup
    
    private func openDatabase() {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.fawenyo.yaiiu"
        ) else {
            print("[BackgroundUploadDatabase] Failed to get app group container")
            return
        }
        
        let dbPath = containerURL.appendingPathComponent("yaiiu.sqlite").path
        openDatabase(at: dbPath)
    }

    private func openDatabase(at dbPath: String) {
        guard sqlite3_open(dbPath, &db) == SQLITE_OK else {
            print("[BackgroundUploadDatabase] Failed to open database at: \(dbPath)")
            db = nil
            return
        }
        
        sqlite3_busy_timeout(db, 5000)

        // WAL mode for concurrent read/write across processes
        // PRAGMA returns a result row, so we need to handle it differently
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA journal_mode=WAL", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_step(stmt) // This will return SQLITE_ROW with the mode value
        }
        sqlite3_finalize(stmt)

        // An app update can launch this extension before the host app ever runs,
        // so it must bring the shared database to the current schema itself.
        if let db {
            DatabaseSchema.prepare(db: db) { level, message in
                print("[BackgroundUploadDatabase] \(level.symbol) \(message)")
            }
        }

        // Older extension builds created RAW jobs without updating has_raw. Repair
        // that durable resource-presence fact so a confirmed primary never hides a
        // failed RAW retry.
        exec("""
            UPDATE hash_cache SET has_raw = 1
            WHERE COALESCE(has_raw, 0) != 1
              AND asset_id IN (
                SELECT DISTINCT asset_id FROM upload_jobs WHERE resource_type = 'raw'
            )
        """)
    }
    
    private func exec(_ sql: String) {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            if let db = db {
                let msg = String(cString: sqlite3_errmsg(db))
                print("[BackgroundUploadDatabase] SQL prepare error: \(msg)")
                print("[BackgroundUploadDatabase] Failed SQL: \(sql)")
            }
            return
        }
        
        if sqlite3_step(stmt) != SQLITE_DONE {
            if let db = db {
                let msg = String(cString: sqlite3_errmsg(db))
                print("[BackgroundUploadDatabase] SQL execution error: \(msg)")
                print("[BackgroundUploadDatabase] Failed SQL: \(sql)")
            }
        }
    }

    // MARK: - Upload Jobs
    
    func createOrUpdateJob(assetId: String, resourceType: String, filename: String, status: UploadJobStatus = .pending) {
        queue.sync {
            let sql = """
                INSERT INTO upload_jobs (asset_id, resource_type, filename, status, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(asset_id, resource_type) DO UPDATE SET status = ?, updated_at = ?
                WHERE status != 'completed'
            """
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            
            let now = Date().timeIntervalSince1970
            sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, resourceType, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, filename, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, status.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 5, now)
            sqlite3_bind_double(stmt, 6, now)
            sqlite3_bind_text(stmt, 7, status.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 8, now)
            
            sqlite3_step(stmt)
        }
    }

    func markResourcePresent(assetId: String, resourceType: String) {
        guard resourceType == "raw" else { return }
        queue.sync {
            let sql = "UPDATE hash_cache SET has_raw = 1 WHERE asset_id = ?"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
    }
    
    func getPendingJobs(limit: Int = 100) -> [UploadJobInfo] {
        queue.sync {
            let sql = """
                SELECT id, asset_id, resource_type, filename, retry_count
                FROM upload_jobs
                WHERE status = 'pending' OR status = 'failed'
                ORDER BY created_at ASC
                LIMIT ?
            """
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            
            sqlite3_bind_int(stmt, 1, Int32(limit))
            
            var jobs: [UploadJobInfo] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                jobs.append(UploadJobInfo(
                    id: Int(sqlite3_column_int64(stmt, 0)),
                    assetLocalIdentifier: String(cString: sqlite3_column_text(stmt, 1)),
                    resourceType: String(cString: sqlite3_column_text(stmt, 2)),
                    filename: String(cString: sqlite3_column_text(stmt, 3)),
                    retryCount: Int(sqlite3_column_int(stmt, 4))
                ))
            }
            return jobs
        }
    }
    
    func updateJobStatus(jobId: Int, status: UploadJobStatus, immichId: String? = nil, errorMessage: String? = nil) {
        queue.sync {
            var sql = "UPDATE upload_jobs SET status = ?, updated_at = ?"
            if immichId != nil { sql += ", immich_id = ?" }
            if errorMessage != nil { sql += ", error_message = ?" }
            if status == .failed { sql += ", retry_count = retry_count + 1" }
            sql += " WHERE id = ?"
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            
            var idx: Int32 = 1
            sqlite3_bind_text(stmt, idx, status.rawValue, -1, SQLITE_TRANSIENT); idx += 1
            sqlite3_bind_double(stmt, idx, Date().timeIntervalSince1970); idx += 1
            
            if let immichId = immichId {
                sqlite3_bind_text(stmt, idx, immichId, -1, SQLITE_TRANSIENT); idx += 1
            }
            if let errorMessage = errorMessage {
                sqlite3_bind_text(stmt, idx, errorMessage, -1, SQLITE_TRANSIENT); idx += 1
            }
            
            sqlite3_bind_int(stmt, idx, Int32(jobId))
            sqlite3_step(stmt)
        }
    }
    
    func deleteCompletedJobs() {
        queue.sync {
            exec("DELETE FROM upload_jobs WHERE status = 'completed'")
        }
    }

    func markJobStatus(assetId: String, resourceType: String, status: UploadJobStatus) {
        queue.sync {
            let sql = "UPDATE upload_jobs SET status = ?, updated_at = ? WHERE asset_id = ? AND resource_type = ?"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            sqlite3_bind_text(stmt, 1, status.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 3, assetId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, resourceType, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
    }

    // Removes tracked jobs (pending/uploading/failed) older than createdBefore whose
    // resource key is absent from the live PhotoKit job set. Such rows represent jobs
    // that vanished from PhotoKit (crash, expiry, library churn); leaving them would
    // make fetchPendingResources skip their assets forever.
    func pruneTrackedJobs(liveKeys: Set<String>, createdBefore: Date) -> Int {
        queue.sync {
            let cutoff = createdBefore.timeIntervalSince1970
            let selectSql = """
                SELECT id, asset_id, resource_type FROM upload_jobs
                WHERE status IN ('pending', 'uploading', 'failed') AND created_at < ?
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, selectSql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            sqlite3_bind_double(stmt, 1, cutoff)

            var doomed: [Int64] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = Int64(sqlite3_column_int64(stmt, 0))
                guard let aPtr = sqlite3_column_text(stmt, 1),
                      let tPtr = sqlite3_column_text(stmt, 2) else { continue }
                let key = "\(String(cString: aPtr))||\(String(cString: tPtr))"
                if !liveKeys.contains(key) { doomed.append(id) }
            }
            guard !doomed.isEmpty else { return 0 }

            sqlite3_exec(db, "BEGIN TRANSACTION", nil, nil, nil)
            let deleteSql = "DELETE FROM upload_jobs WHERE id = ?"
            for id in doomed {
                var del: OpaquePointer?
                if sqlite3_prepare_v2(db, deleteSql, -1, &del, nil) == SQLITE_OK {
                    sqlite3_bind_int64(del, 1, id)
                    sqlite3_step(del)
                }
                sqlite3_finalize(del)
            }
            sqlite3_exec(db, "COMMIT", nil, nil, nil)
            return doomed.count
        }
    }

    // PhotoKit discards every upload job when the extension is disabled. Rows left
    // in-flight would keep their assets excluded from discovery after re-enabling.
    func clearUnfinishedJobs() -> Int {
        queue.sync {
            let sql = "DELETE FROM upload_jobs WHERE status IN ('pending', 'uploading', 'failed')"
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { return 0 }
            return Int(sqlite3_changes(db))
        }
    }

    // Removes a tracking row entirely so createOrUpdateJob can re-insert it for a
    // replacement job; a completed-status row would be skipped by the upsert and a
    // failed-status row would keep the resource classified as inflight.
    func deleteTrackedJob(assetId: String, resourceType: String) {
        queue.sync {
            let sql = "DELETE FROM upload_jobs WHERE asset_id = ? AND resource_type = ?"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, resourceType, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
    }

    // Creation timestamps of locally tracked jobs, keyed "assetId||resourceType".
    func getTrackedJobAges() -> [String: Date] {
        queue.sync {
            var ages = [String: Date]()
            let sql = """
                SELECT asset_id, resource_type, created_at FROM upload_jobs
                WHERE status IN ('pending', 'uploading', 'failed')
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return ages }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let aPtr = sqlite3_column_text(stmt, 0),
                      let tPtr = sqlite3_column_text(stmt, 1) else { continue }
                let key = "\(String(cString: aPtr))||\(String(cString: tPtr))"
                ages[key] = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
            }
            return ages
        }
    }

    func getInflightJobKeys() -> Set<String> {
        queue.sync {
            var keys = Set<String>()
            let sql = """
                SELECT asset_id, resource_type FROM upload_jobs
                WHERE status IN ('pending', 'uploading', 'failed')
            """

            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }

            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return keys }

            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let aPtr = sqlite3_column_text(stmt, 0),
                      let tPtr = sqlite3_column_text(stmt, 1) else { continue }
                let assetId = String(cString: aPtr)
                let type = String(cString: tPtr)
                keys.insert("\(assetId)||\(type)")
            }
            return keys
        }
    }
    
    // MARK: - Uploaded Assets
    
    func recordUploadedAsset(
        assetId: String,
        resourceType: String,
        filename: String,
        immichId: String,
        fileSize: Int64,
        isDuplicate: Bool,
        adjustmentVersion: String? = nil,
        // False for a Live Photo's paired video: the asset is not on the
        // server until its still is, which must still be discovered.
        marksAssetOnServer: Bool = true
    ) {
        queue.sync {
            let sql = """
                INSERT OR REPLACE INTO uploaded_assets
                (asset_id, resource_type, filename, immich_id, file_size, is_duplicate, uploaded_at, asset_adjustment_version)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            
            sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, resourceType, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, filename, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, immichId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 5, fileSize)
            sqlite3_bind_int(stmt, 6, isDuplicate ? 1 : 0)
            sqlite3_bind_double(stmt, 7, Date().timeIntervalSince1970)
            if let adjustmentVersion {
                sqlite3_bind_text(stmt, 8, adjustmentVersion, -1, SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(stmt, 8)
            }
            
            sqlite3_step(stmt)
            if resourceType == "video" { clearLivePhotoVideoMissing(assetId) }
            guard marksAssetOnServer else { return }
            // Per-resource server flags: raw uploads confirm only the raw copy.
            let flagColumn = resourceType == "raw" ? "raw_on_server" : "is_on_server"
            let updateSql = "UPDATE hash_cache SET \(flagColumn) = 1, checked_at = ? WHERE asset_id = ?"
            var updateStmt: OpaquePointer?
            defer { sqlite3_finalize(updateStmt) }

            if sqlite3_prepare_v2(db, updateSql, -1, &updateStmt, nil) == SQLITE_OK {
                sqlite3_bind_double(updateStmt, 1, Date().timeIntervalSince1970)
                sqlite3_bind_text(updateStmt, 2, assetId, -1, SQLITE_TRANSIENT)
                sqlite3_step(updateStmt)
            }
        }
    }
    
    private func clearLivePhotoVideoMissing(_ assetId: String) {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "UPDATE hash_cache SET live_video_missing = 0 WHERE asset_id = ? AND live_video_missing = 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    func isResourceUploaded(assetId: String, resourceType: String) -> Bool {
        queue.sync {
            let sql = "SELECT 1 FROM uploaded_assets WHERE asset_id = ? AND resource_type = ? LIMIT 1"
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
            
            sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, resourceType, -1, SQLITE_TRANSIENT)
            
            return sqlite3_step(stmt) == SQLITE_ROW
        }
    }
    
    /// Whether the app matched the whole asset on the server although this
    /// device uploaded no part of it. With a receipt, another part's job may
    /// still be needed: a Live Photo's video, or the RAW of an uploaded JPEG.
    func isMatchedOnServer(assetId: String) -> Bool {
        queue.sync {
            let sql = """
                SELECT 1 FROM hash_cache AS h
                WHERE h.asset_id = ? AND h.is_on_server = 1 AND (h.has_raw = 0 OR h.raw_on_server = 1)
                  AND h.live_video_missing = 0
                  AND NOT EXISTS (SELECT 1 FROM uploaded_assets AS u WHERE u.asset_id = h.asset_id)
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
            sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
            return sqlite3_step(stmt) == SQLITE_ROW
        }
    }

    func isAnyResourceUploaded(assetId: String) -> Bool {
        queue.sync {
            let sql = "SELECT 1 FROM uploaded_assets WHERE asset_id = ? LIMIT 1"
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
            
            sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
            
            return sqlite3_step(stmt) == SQLITE_ROW
        }
    }
    
    func getUploadedCount() -> Int {
        queue.sync {
            let sql = "SELECT COUNT(DISTINCT asset_id) FROM uploaded_assets"
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                if let db = db {
                    let msg = String(cString: sqlite3_errmsg(db))
                    print("[BackgroundUploadDatabase] getUploadedCount prepare error: \(msg)")
                }
                return 0
            }
            
            guard sqlite3_step(stmt) == SQLITE_ROW else {
                if let db = db {
                    let msg = String(cString: sqlite3_errmsg(db))
                    print("[BackgroundUploadDatabase] getUploadedCount step error: \(msg)")
                }
                return 0
            }
            
            return Int(sqlite3_column_int(stmt, 0))
        }
    }

    // MARK: - Change Token / Persistent Delta Queue

    private func sqliteError(_ operation: String) -> NSError {
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "database unavailable"
        let code = db.map { Int(sqlite3_errcode($0)) } ?? -1
        return NSError(
            domain: "com.fawenyo.yaiiu.background-upload.database",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: "\(operation): \(message)"]
        )
    }

    /// Associates persistent PhotoKit discovery with the active upload destination.
    /// Changing account/server invalidates destination-specific completion state and
    /// forces a new bootstrap, while first-time initialization preserves existing
    /// upload/hash cache data from pre-delta builds.
    func ensureDestinationIdentity(_ identity: String, initialServerMatch: InitialServerMatch) throws -> Bool {
        try queue.sync {
            guard let db else { throw sqliteError("Destination state database unavailable") }

            var selectStmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "SELECT destination_identity FROM background_upload_state WHERE id = 1",
                -1,
                &selectStmt,
                nil
            ) == SQLITE_OK else {
                throw sqliteError("Prepare destination identity read")
            }

            let selectResult = sqlite3_step(selectStmt)
            let hadStateRow = selectResult == SQLITE_ROW
            let existingIdentity: String? = hadStateRow
                ? sqlite3_column_text(selectStmt, 0).map { String(cString: $0) }
                : nil
            sqlite3_finalize(selectStmt)
            selectStmt = nil

            if existingIdentity == identity {
                return false
            }
            guard selectResult == SQLITE_ROW || selectResult == SQLITE_DONE else {
                throw sqliteError("Read destination identity")
            }

            guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION", nil, nil, nil) == SQLITE_OK else {
                throw sqliteError("Begin destination reset")
            }
            var committed = false
            defer {
                if !committed {
                    sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                }
            }

            // A checkpoint created without a destination identity cannot be trusted
            // across an upgrade, so initialization also restarts persistent discovery.
            let checkpointResetSql = [
                "DELETE FROM change_tokens",
                "DELETE FROM background_upload_queue",
            ]
            for sql in checkpointResetSql {
                guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                    throw sqliteError("Reset persistent discovery")
                }
            }

            let destinationChanged = hadStateRow && existingIdentity != nil
            if destinationChanged {
                initialServerMatch.require()
                // These flags describe the previous server/account. Preserve hashes,
                // but require the new destination to reconfirm server presence.
                let destinationSpecificSql = [
                    "DELETE FROM uploaded_assets",
                    "DELETE FROM upload_jobs WHERE status = 'completed'",
                    "UPDATE hash_cache SET is_on_server = 0, raw_on_server = 0, checked_at = NULL",
                ]
                for sql in destinationSpecificSql {
                    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                        throw sqliteError("Reset destination-specific upload state")
                    }
                }
            }

            let upsertSql = """
                INSERT INTO background_upload_state
                    (id, bootstrap_token_data, destination_identity, updated_at)
                VALUES (1, NULL, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    bootstrap_token_data = NULL,
                    destination_identity = excluded.destination_identity,
                    updated_at = excluded.updated_at
            """
            var upsertStmt: OpaquePointer?
            defer { sqlite3_finalize(upsertStmt) }
            guard sqlite3_prepare_v2(db, upsertSql, -1, &upsertStmt, nil) == SQLITE_OK,
                  sqlite3_bind_text(upsertStmt, 1, identity, -1, SQLITE_TRANSIENT) == SQLITE_OK,
                  sqlite3_bind_double(upsertStmt, 2, Date().timeIntervalSince1970) == SQLITE_OK,
                  sqlite3_step(upsertStmt) == SQLITE_DONE else {
                throw sqliteError("Persist destination identity")
            }

            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw sqliteError("Commit destination reset")
            }
            committed = true
            return true
        }
    }

    func loadBootstrapToken() throws -> Data? {
        try queue.sync {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(
                db,
                "SELECT bootstrap_token_data FROM background_upload_state WHERE id = 1",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                throw sqliteError("Prepare bootstrap token read")
            }

            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { return nil }
            guard result == SQLITE_ROW else { throw sqliteError("Read bootstrap token") }
            guard let blob = sqlite3_column_blob(stmt, 0) else { return nil }
            return Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 0)))
        }
    }

    func saveBootstrapToken(_ data: Data) throws {
        try queue.sync {
            let sql = """
                INSERT INTO background_upload_state
                    (id, bootstrap_token_data, destination_identity, updated_at)
                VALUES (1, ?, NULL, ?)
                ON CONFLICT(id) DO UPDATE SET
                    bootstrap_token_data = excluded.bootstrap_token_data,
                    updated_at = excluded.updated_at
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_bind_blob(
                    stmt,
                    1,
                    (data as NSData).bytes,
                    Int32(data.count),
                    SQLITE_TRANSIENT
                  ) == SQLITE_OK,
                  sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_DONE else {
                throw sqliteError("Persist bootstrap token")
            }
        }
    }

    /// Atomically promotes the original bootstrap checkpoint to the persistent
    /// checkpoint and clears bootstrap state after the full reconciliation finishes.
    func promoteBootstrapToken(_ data: Data) throws {
        try queue.sync {
            guard let db else { throw sqliteError("Bootstrap promotion database unavailable") }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION", nil, nil, nil) == SQLITE_OK else {
                throw sqliteError("Begin bootstrap promotion")
            }
            var committed = false
            defer {
                if !committed {
                    sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                }
            }

            let now = Date().timeIntervalSince1970
            let tokenSql = """
                INSERT OR REPLACE INTO change_tokens (id, token_data, updated_at)
                VALUES (1, ?, ?)
            """
            var tokenStmt: OpaquePointer?
            defer { sqlite3_finalize(tokenStmt) }
            guard sqlite3_prepare_v2(db, tokenSql, -1, &tokenStmt, nil) == SQLITE_OK,
                  sqlite3_bind_blob(
                    tokenStmt,
                    1,
                    (data as NSData).bytes,
                    Int32(data.count),
                    SQLITE_TRANSIENT
                  ) == SQLITE_OK,
                  sqlite3_bind_double(tokenStmt, 2, now) == SQLITE_OK,
                  sqlite3_step(tokenStmt) == SQLITE_DONE else {
                throw sqliteError("Persist promoted bootstrap token")
            }

            var clearStmt: OpaquePointer?
            defer { sqlite3_finalize(clearStmt) }
            guard sqlite3_prepare_v2(
                db,
                "UPDATE background_upload_state SET bootstrap_token_data = NULL, updated_at = ? WHERE id = 1",
                -1,
                &clearStmt,
                nil
            ) == SQLITE_OK,
            sqlite3_bind_double(clearStmt, 1, now) == SQLITE_OK,
            sqlite3_step(clearStmt) == SQLITE_DONE else {
                throw sqliteError("Clear bootstrap token after promotion")
            }

            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw sqliteError("Commit bootstrap promotion")
            }
            committed = true
        }
    }

    /// Durably queues assets discovered by bootstrap before a persistent change
    /// checkpoint is established. INSERT OR IGNORE makes replay safe.
    /// `afterNewAssets` keeps a large repair from delaying the backup of photos
    /// that are taken later: the queue is read by time, so it sorts far behind.
    func enqueueAssets(_ assetIds: Set<String>, afterNewAssets: Bool = false) throws {
        guard !assetIds.isEmpty else { return }
        try queue.sync {
            guard let db else { throw sqliteError("Queue database unavailable") }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION", nil, nil, nil) == SQLITE_OK else {
                throw sqliteError("Begin queue transaction")
            }

            var committed = false
            defer {
                if !committed {
                    sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                }
            }

            let sql = """
                INSERT OR IGNORE INTO background_upload_queue (asset_id, enqueued_at)
                VALUES (?, ?)
            """
            let now = (afterNewAssets ? Date.distantFuture : Date()).timeIntervalSince1970

            for assetId in assetIds {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    sqlite3_finalize(stmt)
                    throw sqliteError("Prepare queue insert")
                }
                sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 2, now)
                let result = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
                guard result == SQLITE_DONE else {
                    throw sqliteError("Insert queued asset")
                }
            }

            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw sqliteError("Commit queue transaction")
            }
            committed = true
        }
    }

    /// Takes up photos this database has never seen without waiting for their own
    /// entry in the change history, which then changes nothing. They go to the
    /// front of the upload queue. Returns how many there were.
    func addNewPhotos(_ photos: [LibraryPhoto]) throws -> Int {
        guard !photos.isEmpty else { return 0 }
        return try queue.sync {
            guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION", nil, nil, nil) == SQLITE_OK else {
                throw sqliteError("Begin adding new photos")
            }
            var committed = false
            defer {
                if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            }

            // Any trace means that the photo was handled before. It must not be
            // queued again, for example after its copy was deleted on the server.
            let known = ["local_photo_assets", "hash_cache", "uploaded_assets", "upload_jobs", "background_upload_queue"]
                .map { "EXISTS (SELECT 1 FROM \($0) WHERE asset_id = ?1)" }
                .joined(separator: " OR ")
            let statements = try [
                "SELECT \(known)",
                "INSERT INTO background_upload_queue (asset_id, enqueued_at) VALUES (?1, ?2)",
                "INSERT OR IGNORE INTO foreground_photo_pending_assets (asset_id) VALUES (?1)",
                "INSERT INTO local_photo_assets (asset_id, is_hidden, is_burst_frame) VALUES (?1, 0, ?2)",
            ].map { sql in
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                    throw sqliteError("Prepare adding new photos")
                }
                return statement
            }
            defer { statements.forEach { sqlite3_finalize($0) } }

            var added = 0
            for photo in photos {
                for statement in statements {
                    sqlite3_reset(statement)
                    sqlite3_bind_text(statement, 1, photo.identifier, -1, SQLITE_TRANSIENT)
                }
                guard sqlite3_step(statements[0]) == SQLITE_ROW else { throw sqliteError("Look up new photo") }
                guard sqlite3_column_int(statements[0], 0) == 0 else { continue }
                sqlite3_bind_double(statements[1], 2, Date.distantPast.timeIntervalSince1970)
                sqlite3_bind_int(statements[3], 2, photo.isBurstFrame ? 1 : 0)
                guard statements.dropFirst().allSatisfy({ sqlite3_step($0) == SQLITE_DONE }) else {
                    throw sqliteError("Add new photo")
                }
                added += 1
            }
            statements.forEach { sqlite3_reset($0) }
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw sqliteError("Commit new photos")
            }
            committed = true
            return added
        }
    }

    /// Atomically persists a Photos persistent-change checkpoint with the asset IDs
    /// discovered before that checkpoint. This guarantees that advancing the token
    /// can never strand assets if the extension is terminated immediately afterward.
    ///
    /// `expectedTokenData` is the checkpoint this change was read after (nil when no
    /// row exists yet). When the foreground cursor holds the same bytes, the change
    /// also applies the foreground effects and advances both cursors together.
    /// Pass `allowsForegroundLockstep: false` under Limited Photos access: the
    /// app never advances its cursor on a partial library view, so neither may
    /// the extension.
    func commitPersistentChange(
        insertedAssetIds: Set<String>,
        updatedAssetIds: Set<String>,
        deletedAssetIds: Set<String>,
        assetStates: [String: PhotoAssetChangeState],
        expectedTokenData: Data?,
        tokenData: Data,
        allowsForegroundLockstep: Bool
    ) -> PhotoAssetChangeCommitResult {
        let range = PhotoChangeJournalRange(
            insertedIdentifiers: insertedAssetIds,
            updatedIdentifiers: updatedAssetIds,
            deletedIdentifiers: deletedAssetIds,
            states: assetStates
        )
        return queue.sync {
            guard let db else { return .failed }
            // Do not advance the PhotoKit cursor until every updated asset has
            // version evidence. A missing adjustment version means PhotoKit could
            // not resolve the updated PHAsset yet; replay it on the next run.
            guard range.hasVersionEvidenceForEveryUpdate else { return .failed }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION", nil, nil, nil) == SQLITE_OK else {
                return .failed
            }

            var committed = false
            defer {
                if !committed {
                    sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                }
            }

            guard let cursors = PhotoChangeJournal.readCursors(db: db) else { return .failed }
            guard cursors.background == expectedTokenData else { return .cursorMoved }
            let lockstep = allowsForegroundLockstep && cursors.inLockstep(at: expectedTokenData)

            guard var summary = PhotoChangeJournal.applyBackgroundEffects(db: db, range: range) else {
                return .failed
            }
            if lockstep {
                let states = range.affectedIdentifiers.sorted().compactMap { assetStates[$0] }
                guard PhotoChangeJournal.applyForegroundEffects(
                    db: db,
                    states: states,
                    pendingIdentifiers: range.affectedIdentifiers,
                    deletedIdentifiers: deletedAssetIds
                ) != nil,
                PhotoChangeJournal.writeForegroundCursor(db: db, tokenData: tokenData)
                else { return .failed }
            }
            guard PhotoChangeJournal.writeBackgroundCursor(db: db, tokenData: tokenData),
                  sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                return .failed
            }
            committed = true
            summary.advancedForegroundCursor = lockstep
            return .committed(summary)
        }
    }


    func getQueuedAssetIds(limit: Int) throws -> [String] {
        try queue.sync {
            let sql = """
                SELECT q.asset_id
                FROM background_upload_queue AS q
                WHERE NOT EXISTS (
                    SELECT 1 FROM upload_jobs AS j
                    WHERE j.asset_id = q.asset_id
                      AND j.status IN ('pending', 'uploading', 'failed')
                )
                ORDER BY q.enqueued_at ASC
                LIMIT ?
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw sqliteError("Prepare queued asset read")
            }
            sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))

            var ids: [String] = []
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_ROW {
                    if let ptr = sqlite3_column_text(stmt, 0) {
                        ids.append(String(cString: ptr))
                    }
                } else if result == SQLITE_DONE {
                    break
                } else {
                    throw sqliteError("Read queued assets")
                }
            }
            return ids
        }
    }

    func removeQueuedAsset(_ assetId: String) {
        queue.sync {
            let sql = "DELETE FROM background_upload_queue WHERE asset_id = ?"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
    }

    struct QueuedAssetOnServer {
        let assetId: String
        let enqueuedAt: Double
        /// True when YAIIU recorded an upload for any of the asset's resources.
        let hasUploadReceipt: Bool
    }

    /// Queued assets whose hash is confirmed on the server (primary and any RAW),
    /// in discovery order, starting after `cursor`.
    func getQueuedAssetsOnServer(
        after cursor: (enqueuedAt: Double, assetId: String)?,
        limit: Int
    ) throws -> [QueuedAssetOnServer] {
        try queue.sync {
            let sql = """
                SELECT q.asset_id, q.enqueued_at,
                       EXISTS (SELECT 1 FROM uploaded_assets AS u WHERE u.asset_id = q.asset_id)
                FROM background_upload_queue AS q
                WHERE (q.enqueued_at > ?1 OR (q.enqueued_at = ?1 AND q.asset_id > ?2))
                  AND EXISTS (
                      SELECT 1 FROM hash_cache AS h
                      WHERE h.asset_id = q.asset_id
                        AND h.is_on_server = 1 AND (h.has_raw = 0 OR h.raw_on_server = 1)
                        AND h.live_video_missing = 0
                  )
                  AND NOT EXISTS (
                      SELECT 1 FROM upload_jobs AS j
                      WHERE j.asset_id = q.asset_id
                        AND j.status IN ('pending', 'uploading', 'failed')
                  )
                ORDER BY q.enqueued_at ASC, q.asset_id ASC
                LIMIT ?3
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_bind_double(stmt, 1, cursor?.enqueuedAt ?? -.infinity) == SQLITE_OK,
                  sqlite3_bind_text(stmt, 2, cursor?.assetId ?? "", -1, SQLITE_TRANSIENT) == SQLITE_OK,
                  sqlite3_bind_int(stmt, 3, Int32(max(1, limit))) == SQLITE_OK else {
                throw sqliteError("Prepare queued on-server asset read")
            }

            var rows: [QueuedAssetOnServer] = []
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_ROW {
                    guard let ptr = sqlite3_column_text(stmt, 0) else { continue }
                    rows.append(QueuedAssetOnServer(
                        assetId: String(cString: ptr),
                        enqueuedAt: sqlite3_column_double(stmt, 1),
                        hasUploadReceipt: sqlite3_column_int(stmt, 2) != 0
                    ))
                } else if result == SQLITE_DONE {
                    break
                } else {
                    throw sqliteError("Read queued on-server assets")
                }
            }
            return rows
        }
    }

    func removeQueuedAssets(_ assetIds: Set<String>) throws {
        guard !assetIds.isEmpty else { return }
        try queue.sync {
            guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION", nil, nil, nil) == SQLITE_OK else {
                throw sqliteError("Begin queued asset removal")
            }
            var committed = false
            defer {
                if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(
                db, "DELETE FROM background_upload_queue WHERE asset_id = ?", -1, &stmt, nil
            ) == SQLITE_OK else {
                throw sqliteError("Prepare queued asset removal")
            }
            for assetId in assetIds {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                guard sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT) == SQLITE_OK,
                      sqlite3_step(stmt) == SQLITE_DONE else {
                    throw sqliteError("Remove queued asset")
                }
            }
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw sqliteError("Commit queued asset removal")
            }
            committed = true
        }
    }

    /// Keeps temporarily unresolved assets durable while rotating them behind other
    /// queued work so an iCloud-restoring asset cannot starve later candidates.
    func deferQueuedAssets(_ assetIds: Set<String>) throws {
        guard !assetIds.isEmpty else { return }
        try queue.sync {
            let sql = "UPDATE background_upload_queue SET enqueued_at = ? WHERE asset_id = ?"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw sqliteError("Prepare queued asset deferral")
            }
            let now = Date().timeIntervalSince1970
            for assetId in assetIds {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                guard sqlite3_bind_double(stmt, 1, now) == SQLITE_OK,
                      sqlite3_bind_text(stmt, 2, assetId, -1, SQLITE_TRANSIENT) == SQLITE_OK,
                      sqlite3_step(stmt) == SQLITE_DONE else {
                    throw sqliteError("Defer unresolved queued asset")
                }
            }
        }
    }

    func hasQueuedAssets() throws -> Bool {
        try queue.sync {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(
                db,
                "SELECT 1 FROM background_upload_queue LIMIT 1",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                throw sqliteError("Prepare queue existence read")
            }

            let result = sqlite3_step(stmt)
            if result == SQLITE_ROW { return true }
            if result == SQLITE_DONE { return false }
            throw sqliteError("Read queue existence")
        }
    }

    func clearChangeToken() {
        queue.sync {
            exec("DELETE FROM change_tokens")
        }
    }
    
    func saveChangeToken(_ data: Data?) {
        queue.sync {
            let sql = "INSERT OR REPLACE INTO change_tokens (id, token_data, updated_at) VALUES (1, ?, ?)"
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            
            if let data = data {
                sqlite3_bind_blob(stmt, 1, (data as NSData).bytes, Int32(data.count), SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(stmt, 1)
            }
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            
            sqlite3_step(stmt)
        }
    }
    
    func loadChangeToken() -> Data? {
        queue.sync {
            let sql = "SELECT token_data FROM change_tokens WHERE id = 1"
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            
            guard sqlite3_step(stmt) == SQLITE_ROW,
                  let blob = sqlite3_column_blob(stmt, 0) else { return nil }
            
            let size = sqlite3_column_bytes(stmt, 0)
            return Data(bytes: blob, count: Int(size))
        }
    }
    
    // MARK: - Assets On Server

    // HashManager has already resolved local primary/RAW checksums against
    // server_assets_cache and persisted those results on hash_cache. The extension
    // consumes those flags; server_assets_cache itself has no local asset_id column.
    func getServerCopies() -> ServerCopies {
        queue.sync {
            var copies = ServerCopies()
            let sql = """
                SELECT asset_id, is_on_server, has_raw = 0 OR raw_on_server = 1, live_video_missing
                FROM hash_cache WHERE is_on_server = 1 OR raw_on_server = 1
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                if let db { print("[BackgroundUploadDatabase] getServerCopies: \(String(cString: sqlite3_errmsg(db)))") }
                return copies
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idPtr = sqlite3_column_text(stmt, 0) else { continue }
                let assetId = String(cString: idPtr)
                guard sqlite3_column_int(stmt, 1) == 1 else {
                    copies.rawOnly.insert(assetId)
                    continue
                }
                if sqlite3_column_int(stmt, 2) == 1 {
                    copies.complete.insert(assetId)
                } else {
                    copies.primaryOnly.insert(assetId)
                }
                if sqlite3_column_int(stmt, 3) == 1 { copies.livePhotosWithoutVideo.insert(assetId) }
            }
            return copies
        }
    }
    
    // MARK: - Hash Cache
    
    func saveAssetHash(assetId: String, sha1Hash: String) {
        queue.sync {
            let sql = """
                INSERT OR REPLACE INTO hash_cache (asset_id, sha1_hash, is_on_server, calculated_at)
                VALUES (?, ?, 0, ?)
            """
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            
            sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, sha1Hash, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            
            sqlite3_step(stmt)
        }
    }
    
    func getHashForAsset(assetId: String) -> String? {
        queue.sync {
            let sql = "SELECT sha1_hash FROM hash_cache WHERE asset_id = ?"
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            
            sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
            
            guard sqlite3_step(stmt) == SQLITE_ROW,
                  let cStr = sqlite3_column_text(stmt, 0) else { return nil }
            
            return String(cString: cStr)
        }
    }
    
    func recordHashChecked(assetId: String, sha1Hash: String, isOnServer: Bool) {
        queue.sync {
            // Try update first
            let updateSql = "UPDATE hash_cache SET is_on_server = ?, checked_at = ? WHERE asset_id = ?"
            
            var stmt: OpaquePointer?
            
            if sqlite3_prepare_v2(db, updateSql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, isOnServer ? 1 : 0)
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_bind_text(stmt, 3, assetId, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
            
            // Insert if no row was updated
            if sqlite3_changes(db) == 0 {
                let insertSql = """
                    INSERT INTO hash_cache (asset_id, sha1_hash, is_on_server, calculated_at, checked_at)
                    VALUES (?, ?, ?, ?, ?)
                """
                
                if sqlite3_prepare_v2(db, insertSql, -1, &stmt, nil) == SQLITE_OK {
                    let now = Date().timeIntervalSince1970
                    sqlite3_bind_text(stmt, 1, assetId, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 2, sha1Hash, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int(stmt, 3, isOnServer ? 1 : 0)
                    sqlite3_bind_double(stmt, 4, now)
                    sqlite3_bind_double(stmt, 5, now)
                    sqlite3_step(stmt)
                }
                sqlite3_finalize(stmt)
            }
        }
    }
    
    func getAssetsConfirmedOnServer() -> Set<String> {
        queue.sync {
            var ids = Set<String>()
            let sql = "SELECT asset_id FROM hash_cache WHERE is_on_server = 1"
            
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return ids }
            
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 0) {
                    ids.insert(String(cString: cStr))
                }
            }
            return ids
        }
    }
    
    func clearHashCache() {
        queue.sync {
            exec("DELETE FROM hash_cache")
        }
    }
}

// MARK: - Types

enum UploadJobStatus: String {
    case pending
    case uploading
    case completed
    case failed
}

struct UploadJobInfo {
    let id: Int
    let assetLocalIdentifier: String
    let resourceType: String
    let filename: String
    let retryCount: Int
}
