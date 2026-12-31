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
    var message: String
    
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
    
    init(from parsed: ParsedLogEntry) {
        self.init(
            timestamp: parsed.timestamp, level: parsed.level, category: parsed.category, message: parsed.message
        )
    }
    
    init(timestamp: Date, level: LogLevel, category: String, message: String) {
        self.id = UUID()
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
    }
}

/// Marks how far a reader has followed the app and background upload logs.
struct LogCursor {
    /// Nil until the app log has been read.
    fileprivate var appOffset: Int?
    fileprivate var backgroundOffset = 0
}

// MARK: - Log Service

class LogService {
    static let shared = LogService()
    
    private let osLog = OSLog(subsystem: Bundle.main.bundleIdentifier ?? "com.fawenyo.yaiiu", category: "PhotosUploader")
    
    /// The app log is not limited in size; only this much of its end is read.
    private static let appLogTailBytes = 2 * 1024 * 1024
    private let logFileURL: URL
    private let backgroundLogFileURL: URL?
    private let fileWriter: LogFileWriter
    
    private static let legacyLogRegex = try! NSRegularExpression(pattern: #"^\[([^\]]+)\] (.+)$"#)
    private static let legacyTimestampFormatter = ISO8601DateFormatter()
    
    init(
        logFileURL: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("yaiiu.log"),
        backgroundLogFileURL: URL? = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: "group.com.fawenyo.yaiiu")?
            .appendingPathComponent("background_upload.log")
    ) {
        self.logFileURL = logFileURL
        self.backgroundLogFileURL = backgroundLogFileURL
        fileWriter = LogFileWriter(fileURL: logFileURL, queueLabel: "com.fawenyo.yaiiu.logservice.file")
    }
    
    // MARK: - Logging
    
    func log(_ message: String, level: LogLevel, category: LogCategory) {
        guard level >= SharedSettings.shared.logLevel else { return }
        os_log("%{public}@ [%{public}@] %{public}@", log: osLog, type: level.osLogType, level.symbol, category.rawValue, message)
        fileWriter.append(level: level, category: category.rawValue, message: message)
    }
    
    // MARK: - Export Functions
    
    func getLogFileURL() -> URL? {
        let fileURL = logFileURL
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        return fileURL
    }
    
    func clearLogs() {
        fileWriter.removeFile()
        
        // Also clear background upload logs
        clearBackgroundLogs()
        
        log("Logs cleared", level: .info, category: .app)
    }
    
    func getLogFileSizeString() -> String {
        fileWriter.waitForWrites()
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
    
    // MARK: - Reading
    
    /// Where reading the app log starts. A line cut off there is not recognized as an entry.
    private var appLogTailOffset: Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: logFileURL.path)
        return max(0, (attributes?[.size] as? Int ?? 0) - Self.appLogTailBytes)
    }
    
    /// Entries written after `offset`, which advances past them.
    /// With a limit, only the newest `limit` entries at or above `level` are parsed.
    private func entries(in url: URL?, level: LogLevel?, limit: Int?, from offset: inout Int) -> [LogEntry] {
        guard let url, let data = LogFileWriter.readNewLines(of: url, from: &offset) else {
            return []
        }
        
        var entries: [LogEntry] = []
        /// Further lines of the message that is read next.
        var continuation: [String] = []
        
        // Split as bytes: "\r\n" is a single Character, which does not equal "\n".
        let lines = data.dropLast().split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        for bytes in lines.reversed() {
            if let limit, entries.count >= limit { break }
            let line = String(decoding: bytes.last == UInt8(ascii: "\r") ? bytes.dropLast() : bytes, as: UTF8.self)
            guard var entry = LogFormatter.parseLogLine(line).map(LogEntry.init) ?? parseLegacyLogLine(line) else {
                continuation.append(line)
                continue
            }
            if !continuation.isEmpty {
                entry.message = ([entry.message] + continuation.reversed()).joined(separator: "\n")
                continuation = []
            }
            if let level, entry.level < level { continue }
            entries.append(entry)
        }
        
        return entries.reversed()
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
            timestamp: timestamp, level: .info, category: LogCategory.backgroundUpload.rawValue, message: message
        )
    }
    
    /// Get all logs merged (app logs + background upload logs), sorted by timestamp
    func getAllMergedLogEntries() -> [LogEntry] {
        var cursor = LogCursor()
        return mergedLogEntries(after: &cursor)
    }
    
    /// Merged entries added since `cursor`, sorted by timestamp; advances the cursor.
    func mergedLogEntries(after cursor: inout LogCursor, level: LogLevel? = nil, limit: Int? = nil) -> [LogEntry] {
        fileWriter.waitForWrites()
        var appOffset = cursor.appOffset ?? appLogTailOffset
        var allEntries = entries(in: logFileURL, level: level, limit: limit, from: &appOffset)
        cursor.appOffset = appOffset
        allEntries += entries(in: backgroundLogFileURL, level: level, limit: limit, from: &cursor.backgroundOffset)
        
        // Sort by timestamp
        allEntries.sort { $0.timestamp < $1.timestamp }
        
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
    
    /// Lines in the logs that are shown and exported.
    func getTotalLogCount() -> Int {
        fileWriter.waitForWrites()
        return lineCount(of: logFileURL, from: appLogTailOffset) + lineCount(of: backgroundLogFileURL, from: 0)
    }
    
    private func lineCount(of url: URL?, from offset: Int) -> Int {
        guard let url, let data = try? Data(contentsOf: url, options: .mappedIfSafe), offset < data.count else {
            return 0
        }
        let newline = UInt8(ascii: "\n")
        let count = data[offset...].withUnsafeBytes { bytes in
            bytes.reduce(0) { $1 == newline ? $0 + 1 : $0 }
        }
        return data.last == newline ? count : count + 1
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
            log("Failed to export logs: \(error.localizedDescription)", level: .error, category: .app)
            return nil
        }
    }
}

// MARK: - Convenience Global Functions

func logDebug(_ message: String, category: LogCategory = .app) {
    LogService.shared.log(message, level: .debug, category: category)
}

func logInfo(_ message: String, category: LogCategory = .app) {
    LogService.shared.log(message, level: .info, category: category)
}

func logWarning(_ message: String, category: LogCategory = .app) {
    LogService.shared.log(message, level: .warning, category: category)
}

func logError(_ message: String, category: LogCategory = .app) {
    LogService.shared.log(message, level: .error, category: category)
}
