import SwiftUI

@main
struct YAIIUApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var settingsManager = SettingsManager()
    @StateObject private var uploadManager = UploadManager()
    @StateObject private var migrationManager = MigrationManager()
    
    init() {
        AppRuntimeState.shared.startObserving()
        TemporaryFileCleanup.purgeStaleFiles()
        BackgroundJournalCatchUp.register()
    }
    
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settingsManager)
                .environmentObject(uploadManager)
                .environmentObject(migrationManager)
                .task {
                    await migrationManager.performMigrationIfNeeded(settingsManager: settingsManager)
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background { BackgroundJournalCatchUp.schedule() }
        }
    }
}

// MARK: - Temporary File Cleanup

/// Removes leftover temporary files that may accumulate when the app is
/// terminated mid-upload (e.g. user force-quits, system kills the process).
enum TemporaryFileCleanup {

    /// Fire-and-forget cleanup dispatched at low QoS so it never
    /// contends with app launch or upload work.
    static func purgeStaleFiles() {
        DispatchQueue.global(qos: .utility).async {
            cleanDirectory(at: FileManager.default.temporaryDirectory)

            if let groupContainer = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: "group.com.fawenyo.yaiiu"
            ) {
                let groupTmp = groupContainer.appendingPathComponent("tmp", isDirectory: true)
                cleanDirectory(at: groupTmp)
            }
        }
    }

    private static let staleThreshold: TimeInterval = 3600

    private static let legacyUploadExtensions: Set<String> = ["multipart"]

    private static func cleanDirectory(at url: URL) {
        let fm = FileManager.default

        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: .skipsHiddenFiles
            )
        } catch {
            logDebug("Temp directory not readable at \(url.lastPathComponent): \(error.localizedDescription)", category: .app)
            return
        }

        let cutoff = Date().addingTimeInterval(-staleThreshold)
        var removedCount = 0

        for entry in entries {
            let isLegacyUploadFile = legacyUploadExtensions.contains(entry.pathExtension)

            if !isLegacyUploadFile {
                guard let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey]),
                      let modDate = values.contentModificationDate,
                      modDate < cutoff else {
                    continue
                }
            }

            do {
                try fm.removeItem(at: entry)
                removedCount += 1
            } catch {
                logDebug(
                    "Skipped temp item \(entry.lastPathComponent): \(error.localizedDescription)",
                    category: .app
                )
            }
        }

        if removedCount > 0 {
            logInfo(
                "Purged \(removedCount) stale temporary file(s) from \(url.lastPathComponent)",
                category: .app
            )
        }
    }
}

/// Handles app version migrations and one-time setup tasks.
@MainActor
final class MigrationManager: ObservableObject {
    @Published var isSyncingCloudIds = false
    @Published var cloudIdSyncProgress: Double = 0
    @Published var cloudIdSyncStatus: String = ""
    @Published var cloudIdSyncResult: CloudIdSyncResult?
    @Published var requiresReLogin: Bool = false
    @Published var showReLoginDialog: Bool = false

    enum CloudIdSyncResult: Equatable {
        case success(Int)
        case error(String)
    }

    /// Checks and performs migrations based on version upgrade.
    func performMigrationIfNeeded(settingsManager: SettingsManager) async {
        let currentVersion = BuildInfo.version
        let lastVersion = SharedSettings.shared.lastAppVersion

        // Skip if user is not logged in
        guard settingsManager.isLoggedIn else {
            return
        }

        // v0.1.4: switched from API key to username/password login.
        // Prompt existing users to re-login. The actual logout is deferred until
        // the user confirms the dialog (see confirmReLogin), so lastAppVersion is
        // not bumped here - this keeps the dialog showing if the app is killed
        // before confirmation.
        if let last = lastVersion, isVersionLessThan(last, "0.1.4") {
            logInfo("Migration: prompting re-login for upgrade from \(last) to \(currentVersion)", category: .app)
            showReLoginDialog = true
            return
        }

        // If sync is already completed, just update version and exit.
        if SharedSettings.shared.cloudIdSyncCompleted {
            SharedSettings.shared.lastAppVersion = currentVersion
            await backfillAdjustmentTimesIfNeeded(settingsManager: settingsManager)
            return
        }

        // Trigger iCloud ID sync on upgrade from versions before 0.1.0
        // or when lastVersion is nil (fresh install with imported data)
        let needsCloudIdSync: Bool
        if let last = lastVersion {
            needsCloudIdSync = isVersionLessThan(last, "0.1.0")
        } else {
            // No previous version recorded - check if there are uploaded assets
            let hasUploadedAssets = await Task.detached {
                UploadRecordRepository().getUploadedCount() > 0
            }.value
            needsCloudIdSync = hasUploadedAssets
        }

        if needsCloudIdSync {
            logInfo("Migration: triggering iCloud ID sync (upgrade from \(lastVersion ?? "unknown") to \(currentVersion))", category: .app)
            await triggerCloudIdSync(settingsManager: settingsManager)
        }

        // Update version if sync completed, or if it was never needed.
        // If it failed, the version is not updated, allowing a retry on next launch.
        if SharedSettings.shared.cloudIdSyncCompleted || !needsCloudIdSync {
            SharedSettings.shared.lastAppVersion = currentVersion
        }
        // Installs that never needed the legacy sync still need the backfill.
        if !needsCloudIdSync {
            await backfillAdjustmentTimesIfNeeded(settingsManager: settingsManager)
        }
    }

    /// Earlier uploads lack the PhotoKit adjustment time that lets a reinstall
    /// reuse their checksums. The iCloud ID sync publishes it wherever a local
    /// hash proves the server bytes; that proof needs a server cache baseline,
    /// so the backfill waits for the first completed server sync.
    private func backfillAdjustmentTimesIfNeeded(settingsManager: SettingsManager) async {
        guard !SharedSettings.shared.adjustmentTimeBackfillCompleted,
              await Self.hasServerBaseline() else { return }
        logInfo("Migration: publishing adjustment times for earlier uploads", category: .app)
        await triggerCloudIdSync(settingsManager: settingsManager)
    }

    private static func hasServerBaseline() async -> Bool {
        await Task.detached { DatabaseManager.shared.getSyncMetadata()?.lastSyncTime != nil }.value
    }
    
    /// Confirms the v0.1.4 re-login prompt: logs out and routes the user to the
    /// login screen. Called when the user acknowledges the re-login dialog.
    func confirmReLogin(settingsManager: SettingsManager) {
        SharedSettings.shared.lastAppVersion = BuildInfo.version
        settingsManager.logout()
        requiresReLogin = true
        showReLoginDialog = false
    }

    /// Manually trigger iCloud ID sync.
    func triggerCloudIdSync(settingsManager: SettingsManager) async {
        guard #available(iOS 16, *) else {
            cloudIdSyncResult = .error("Requires iOS 16 or later")
            return
        }
        
        guard !isSyncingCloudIds else { return }
        
        let serverURL = settingsManager.activeServerURL
        let apiKey = settingsManager.apiKey
        
        guard !serverURL.isEmpty && !apiKey.isEmpty else {
            cloudIdSyncResult = .error("Server not configured")
            return
        }
        
        isSyncingCloudIds = true
        cloudIdSyncProgress = 0
        cloudIdSyncStatus = ""
        cloudIdSyncResult = nil
        // Without a server cache nothing can be proven, so a sync now does
        // not count as the adjustment time backfill.
        let hadServerBaseline = await Self.hasServerBaseline()

        do {
            let count = try await CloudIdSyncService.shared.syncCloudIds(
                serverURL: serverURL,
                apiKey: apiKey,
                progressHandler: { [weak self] (progress: Double, status: String) in
                    Task { @MainActor in
                        self?.cloudIdSyncProgress = progress
                        self?.cloudIdSyncStatus = status
                    }
                }
            )
            
            SharedSettings.shared.cloudIdSyncCompleted = true
            if hadServerBaseline {
                SharedSettings.shared.adjustmentTimeBackfillCompleted = true
            }
            cloudIdSyncResult = .success(count)
            logInfo("iCloud ID sync completed: \(count) assets updated", category: .app)
        } catch {
            cloudIdSyncResult = .error(error.localizedDescription)
            logError("iCloud ID sync failed: \(error.localizedDescription)", category: .app)
        }
        
        isSyncingCloudIds = false
    }
    
    /// Simple semantic version comparison.
    private func isVersionLessThan(_ version: String, _ target: String) -> Bool {
        let v1 = version.split(separator: ".").compactMap { Int($0) }
        let v2 = target.split(separator: ".").compactMap { Int($0) }
        
        for i in 0..<max(v1.count, v2.count) {
            let a = i < v1.count ? v1[i] : 0
            let b = i < v2.count ? v2[i] : 0
            if a < b { return true }
            if a > b { return false }
        }
        return false
    }
}
