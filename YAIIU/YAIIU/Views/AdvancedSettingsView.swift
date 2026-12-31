import SwiftUI

/// Maintenance and diagnostics that everyday use does not need.
struct AdvancedSettingsView: View {
    @State private var showingImportView = false
    @State private var showingClearLogsAlert = false
    @State private var cachedHashCount = 0
    @State private var logFileSize = ""
    @State private var logCount = 0
    @State private var logLevel = SharedSettings.shared.logLevel
    @State private var exportedLogURL: URL?
    @State private var exportedDatabaseURL: URL?

    var body: some View {
        List {
            Section(L10n.Settings.dataManagement) {
                LabeledContent(L10n.Settings.cachedHashCount, value: cachedHashCount, format: .number)
                Button(L10n.Settings.importImmichData) { showingImportView = true }
                CloudIdSyncButton()
                Button(L10n.Settings.exportDatabase, action: exportDatabase)
            }

            Section(L10n.Settings.logs) {
                Picker(L10n.Settings.logLevel, selection: $logLevel) {
                    ForEach(LogLevel.allCases, id: \.self) { level in
                        Text(level.rawValue).tag(level)
                    }
                }
                .onChange(of: logLevel) { _, level in
                    SharedSettings.shared.logLevel = level
                }

                LabeledContent(L10n.Settings.logCount, value: logCount, format: .number)
                LabeledContent(L10n.Settings.logFileSize, value: logFileSize)

                NavigationLink(L10n.Settings.viewLogs, destination: LogViewerView())
                Button(L10n.Settings.exportLogs, action: exportLogs)
                Button(L10n.Settings.clearLogs, role: .destructive) { showingClearLogsAlert = true }
            }
        }
        .navigationTitle(L10n.Settings.advanced)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loadHashCount()
            loadLogStats()
        }
        .alert(L10n.Settings.clearLogsConfirmTitle, isPresented: $showingClearLogsAlert) {
            Button(L10n.Settings.clearLogsCancel, role: .cancel) { }
            Button(L10n.Settings.clearLogs, role: .destructive) {
                LogService.shared.clearLogs()
                loadLogStats()
            }
        } message: {
            Text(L10n.Settings.clearLogsConfirmMessage)
        }
        .sheet(isPresented: $showingImportView) {
            ImportDatabaseView()
                .onDisappear(perform: loadHashCount)
        }
        .sheet(item: $exportedLogURL) { url in
            ShareSheet(activityItems: [url])
        }
        .sheet(item: $exportedDatabaseURL) { url in
            ShareSheet(activityItems: [url])
        }
    }

    private func loadHashCount() {
        DatabaseManager.shared.getHashCacheStatsAsync { total, _, _ in
            cachedHashCount = total
        }
    }

    private func loadLogStats() {
        // Use total log count including background upload logs
        logCount = LogService.shared.getTotalLogCount()
        logFileSize = LogService.shared.getLogFileSizeString()
    }

    private func exportLogs() {
        logInfo("User requested log export", category: .app)
        // Export all merged logs (app + background upload)
        Task {
            exportedLogURL = await Task.detached { LogService.shared.exportAllLogsToFile() }.value
        }
    }

    private func exportDatabase() {
        logInfo("User requested database export", category: .app)
        let appGroupIdentifier = "group.com.fawenyo.yaiiu"
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) else {
            logError("Failed to get app group container for database export", category: .database)
            return
        }

        let sourceURL = containerURL.appendingPathComponent("yaiiu.sqlite")
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            logError("Database file not found at \(sourceURL.path)", category: .database)
            return
        }

        SQLiteConnection.shared.dbQueue.async {
            SQLiteConnection.shared.checkpointWAL()

            let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent("yaiiu-export.sqlite")
            do {
                if FileManager.default.fileExists(atPath: exportURL.path) {
                    try FileManager.default.removeItem(at: exportURL)
                }
                try FileManager.default.copyItem(at: sourceURL, to: exportURL)
                DispatchQueue.main.async {
                    exportedDatabaseURL = exportURL
                }
            } catch {
                logError("Failed to export database: \(error.localizedDescription)", category: .database)
            }
        }
    }
}
