import Foundation
import SQLite3

final class SQLiteConnection {
    static let shared = SQLiteConnection()
    
    private(set) var db: OpaquePointer?
    let dbQueue = DispatchQueue(label: "com.fawenyo.yaiiu.database", qos: .userInitiated)
    
    private let dbName = "yaiiu.sqlite"
    private var isInitialized = false
    private let initLock = NSLock()
    
    private init(databasePath: String? = nil) {
        dbQueue.async { [weak self] in
            guard let self else { return }
            if let databasePath {
                self.openDatabaseAtPath(databasePath)
            } else {
                self.openDatabase()
            }
            if let db = self.db {
                DatabaseSchema.prepare(db: db) { level, message in
                    switch level {
                    case .debug: logDebug(message, category: .database)
                    case .info: logInfo(message, category: .database)
                    case .warning: logWarning(message, category: .database)
                    case .error: logError(message, category: .database)
                    }
                }
            }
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
