import Foundation
import os.log

// MARK: - OSLog Type Extension

extension LogLevel {
    var osLogType: OSLogType {
        switch self {
        case .debug: return .debug
        case .info: return .info
        case .warning: return .default
        case .error: return .error
        }
    }
}

// MARK: - Log Entry

struct LogEntry: Identifiable {
    let id: UUID
    let timestamp: Date
    let level: LogLevel
    let category: String
    let message: String
    let file: String
    let function: String
    let line: Int
    
    var formattedTimestamp: String {
        LogFormatter.formatTimestamp(timestamp)
    }
    
    var formattedEntry: String {
        LogFormatter.formatLogEntry(
            timestamp: timestamp,
            level: level,
            category: category,
            message: message
        )
    }
    
    var detailedEntry: String {
        "\(formattedEntry) (\(file):\(line) \(function))"
    }
    
    /// Initialize from a parsed log entry (without source location info)
    init(from parsed: ParsedLogEntry) {
        self.id = UUID()
        self.timestamp = parsed.timestamp
        self.level = parsed.level
        self.category = parsed.category
        self.message = parsed.message
        self.file = ""
        self.function = ""
        self.line = 0
    }
    
    init(id: UUID, timestamp: Date, level: LogLevel, category: String, message: String, file: String, function: String, line: Int) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
        self.file = file
        self.function = function
        self.line = line
    }
}

/// Marks how far a reader has followed the app and background upload logs.
struct LogCursor {
    fileprivate var appendedCount = 0
    fileprivate var backgroundOffset = 0
}

// MARK: - Log Service

class LogService {
    static let shared = LogService()
    
    private let osLog = OSLog(subsystem: Bundle.main.bundleIdentifier ?? "com.fawenyo.yaiiu", category: "PhotosUploader")
    
    private var logEntries: [LogEntry] = []
    /// Entries ever appended, including those already trimmed from `logEntries`.
    private var appendedCount = 0
    private let logQueue = DispatchQueue(label: "com.fawenyo.yaiiu.logservice", qos: .utility)
    private let maxLogEntries = 10000
    // Trim in chunks so appends past the cap do not memmove the whole array each time.
    private let logEntriesTrimSlack = 1000
    private let loadTailBytes: UInt64 = 2 * 1024 * 1024
    private let logFileName = "yaiiu.log"
    private let appGroupID = "group.com.fawenyo.yaiiu"
    private let backgroundLogFileName = "background_upload.log"
    private lazy var fileWriter = LogFileWriter(fileURL: logFileURL, queueLabel: "com.fawenyo.yaiiu.logservice.file")
    
    private static let legacyLogRegex = try! NSRegularExpression(pattern: #"^\[([^\]]+)\] (.+)$"#)
    private static let legacyTimestampFormatter = ISO8601DateFormatter()
    
    private init() {
        // First item on logQueue, so later appends land after the loaded history.
        logQueue.async { [weak self] in
            self?.loadLogsFromDisk()
        }
    }
    
    // MARK: - Logging Methods
    
    func debug(_ message: String, category: LogCategory = .app, file: String = #file, function: String = #function, line: Int = #line) {
        log(message, level: .debug, category: category, file: file, function: function, line: line)
    }
    
    func info(_ message: String, category: LogCategory = .app, file: String = #file, function: String = #function, line: Int = #line) {
        log(message, level: .info, category: category, file: file, function: function, line: line)
    }
    
    func warning(_ message: String, category: LogCategory = .app, file: String = #file, function: String = #function, line: Int = #line) {
        log(message, level: .warning, category: category, file: file, function: function, line: line)
    }
    
    func error(_ message: String, category: LogCategory = .app, file: String = #file, function: String = #function, line: Int = #line) {
        log(message, level: .error, category: category, file: file, function: function, line: line)
    }
    
    private func log(_ message: String, level: LogLevel, category: LogCategory, file: String, function: String, line: Int) {
        guard level >= SharedSettings.shared.logLevel else { return }
        let fileName = (file as NSString).lastPathComponent
        
        let entry = LogEntry(
            id: UUID(),
            timestamp: Date(),
            level: level,
            category: category.rawValue,
            message: message,
            file: fileName,
            function: function,
            line: line
        )
        
        // Log to system console
        os_log("%{public}@ [%{public}@] %{public}@", log: osLog, type: level.osLogType, level.symbol, category.rawValue, message)
        
        // Store log entry
        logQueue.async { [weak self] in
            self?.storeLogEntry(entry)
        }
    }
    
    private func storeLogEntry(_ entry: LogEntry) {
        logEntries.append(entry)
        appendedCount += 1
        
        if logEntries.count > maxLogEntries + logEntriesTrimSlack {
            logEntries.removeFirst(logEntries.count - maxLogEntries)
        }
        
        fileWriter.appendLine(entry.formattedEntry)
    }
    
    // MARK: - File Operations
    
    private var logFileURL: URL {
        let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documentsDirectory.appendingPathComponent(logFileName)
    }
    
    private func loadLogsFromDisk() {
        guard let data = LogFileWriter.readTail(of: logFileURL, maxBytes: loadTailBytes) else { return }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        for line in lines.suffix(maxLogEntries) {
            if let entry = parseLogLine(String(line)) {
                logEntries.append(entry)
            }
        }
        appendedCount = logEntries.count
    }
    
    private func parseLogLine(_ line: String) -> LogEntry? {
        guard let parsed = LogFormatter.parseLogLine(line) else {
            return nil
        }
        return LogEntry(from: parsed)
    }
    
    // MARK: - Export Functions
    
    func getLogFileURL() -> URL? {
        let fileURL = logFileURL
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        return fileURL
    }
    
    func clearLogs() {
        logQueue.async { [weak self] in
            guard let self = self else { return }
            self.logEntries.removeAll()
            self.fileWriter.removeFile()
        }
        
        // Also clear background upload logs
        clearBackgroundLogs()
        
        info("Logs cleared", category: .app)
    }
    
    func getLogCount() -> Int {
        return logQueue.sync { logEntries.count }
    }
    
    func getLogFileSizeString() -> String {
        var totalSize: Int64 = 0
        
        // Main app log file size
        if let attributes = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
           let fileSize = attributes[.size] as? Int64 {
            totalSize += fileSize
        }
        
        // Background upload log file size
        if let bgLogURL = backgroundLogFileURL,
           let attributes = try? FileManager.default.attributesOfItem(atPath: bgLogURL.path),
           let fileSize = attributes[.size] as? Int64 {
            totalSize += fileSize
        }
        
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: totalSize)
    }
    
    // MARK: - Background Upload Log Integration
    
    private var backgroundLogFileURL: URL? {
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else {
            return nil
        }
        return containerURL.appendingPathComponent(backgroundLogFileName)
    }
    
    /// Read and parse background upload logs from App Group shared container,
    /// starting at `offset` and advancing it.
    /// With a limit, only the newest `limit` entries at or above `level` are parsed.
    private func loadBackgroundLogs(level: LogLevel?, limit: Int?, from offset: inout Int) -> [LogEntry] {
        guard let logURL = backgroundLogFileURL,
              let data = LogFileWriter.readNewLines(of: logURL, from: &offset) else {
            return []
        }
        
        var entries: [LogEntry] = []
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        
        for line in lines.reversed() {
            if let limit = limit, entries.count >= limit { break }
            guard let entry = parseBackgroundLogLine(String(line)) else { continue }
            if let level = level, entry.level < level { continue }
            entries.append(entry)
        }
        
        return entries.reversed()
    }
    
    /// Parse background upload log line.
    /// Supports unified format and legacy ISO8601 format for backward compatibility.
    private func parseBackgroundLogLine(_ line: String) -> LogEntry? {
        // Try unified format first using shared LogFormatter
        if let parsed = LogFormatter.parseLogLine(line) {
            return LogEntry(from: parsed)
        }
        
        // Fallback: Try legacy ISO8601 format for backward compatibility
        // Format: "[2024-01-01T12:00:00Z] Message"
        return parseLegacyLogLine(line)
    }
    
    /// Parse legacy log format: "[2024-01-01T12:00:00Z] Message"
    private func parseLegacyLogLine(_ line: String) -> LogEntry? {
        guard let match = Self.legacyLogRegex.firstMatch(in: line, options: [], range: NSRange(line.startIndex..., in: line)),
              let timestampRange = Range(match.range(at: 1), in: line),
              let messageRange = Range(match.range(at: 2), in: line) else {
            return nil
        }
        
        let timestampStr = String(line[timestampRange])
        let message = String(line[messageRange])
        
        guard let timestamp = Self.legacyTimestampFormatter.date(from: timestampStr) else {
            return nil
        }
        
        return LogEntry(
            id: UUID(),
            timestamp: timestamp,
            level: .info,
            category: LogCategory.backgroundUpload.rawValue,
            message: message,
            file: "",
            function: "",
            line: 0
        )
    }
    
    /// Get all logs merged (app logs + background upload logs), sorted by timestamp
    func getAllMergedLogEntries() -> [LogEntry] {
        var cursor = LogCursor()
        return mergedLogEntries(after: &cursor)
    }
    
    /// Merged entries added since `cursor`, sorted by timestamp; advances the cursor.
    func mergedLogEntries(after cursor: inout LogCursor, level: LogLevel? = nil, limit: Int? = nil) -> [LogEntry] {
        var allEntries: [LogEntry] = []
        
        // Get main app logs
        logQueue.sync {
            allEntries.append(contentsOf: logEntries.suffix(appendedCount - cursor.appendedCount))
            cursor.appendedCount = appendedCount
        }
        
        // Get background upload logs
        allEntries.append(contentsOf: loadBackgroundLogs(level: level, limit: limit, from: &cursor.backgroundOffset))
        
        // Sort by timestamp
        allEntries.sort { $0.timestamp < $1.timestamp }
        
        // Filter by level if specified
        if let level = level {
            allEntries = allEntries.filter { $0.level >= level }
        }
        
        // Apply limit
        if let limit = limit {
            allEntries = Array(allEntries.suffix(limit))
        }
        
        return allEntries
    }
    
    /// Clear background upload logs from App Group container
    func clearBackgroundLogs() {
        guard let logURL = backgroundLogFileURL else { return }
        try? FileManager.default.removeItem(at: logURL)
    }
    
    /// Get total log count including background logs
    func getTotalLogCount() -> Int {
        let mainCount = logQueue.sync { logEntries.count }
        
        guard let logURL = backgroundLogFileURL,
              let data = try? Data(contentsOf: logURL, options: .mappedIfSafe) else {
            return mainCount
        }
        
        let newline = UInt8(ascii: "\n")
        var backgroundCount = data.withUnsafeBytes { bytes in
            bytes.reduce(0) { $1 == newline ? $0 + 1 : $0 }
        }
        if let last = data.last, last != newline {
            backgroundCount += 1
        }
        return mainCount + backgroundCount
    }
    
    /// Export all logs (merged) to file
    func exportAllLogsToFile() -> URL? {
        let exportDirectory = FileManager.default.temporaryDirectory
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd_HHmmss"
        let fileName = "yaiiu_log_\(dateFormatter.string(from: Date())).txt"
        let exportURL = exportDirectory.appendingPathComponent(fileName)
        
        do {
            let entries = getAllMergedLogEntries()
            let content = entries.map { $0.formattedEntry }.joined(separator: "\n")
            try content.write(to: exportURL, atomically: true, encoding: .utf8)
            return exportURL
        } catch {
            self.error("Failed to export logs: \(error.localizedDescription)", category: .app)
            return nil
        }
    }
}

// MARK: - Convenience Global Functions

func logDebug(_ message: String, category: LogCategory = .app, file: String = #file, function: String = #function, line: Int = #line) {
    LogService.shared.debug(message, category: category, file: file, function: function, line: line)
}

func logInfo(_ message: String, category: LogCategory = .app, file: String = #file, function: String = #function, line: Int = #line) {
    LogService.shared.info(message, category: category, file: file, function: function, line: line)
}

func logWarning(_ message: String, category: LogCategory = .app, file: String = #file, function: String = #function, line: Int = #line) {
    LogService.shared.warning(message, category: category, file: file, function: function, line: line)
}

func logError(_ message: String, category: LogCategory = .app, file: String = #file, function: String = #function, line: Int = #line) {
    LogService.shared.error(message, category: category, file: file, function: function, line: line)
}
