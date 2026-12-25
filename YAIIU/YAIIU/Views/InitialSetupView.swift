import SwiftUI

struct InitialSetupView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    
    @State private var syncState: SyncState = .idle
    @State private var syncProgressText: String = ""
    @State private var syncedAssetCount: Int = 0
    @State private var errorMessage: String?
    
    enum SyncState {
        case idle
        case syncing
        case completed
        case failed
    }
    
    var body: some View {
        SetupScreen(
            step: 1,
            symbol: symbolName,
            symbolColor: symbolColor,
            title: titleText,
            message: subtitleText
        ) {
            if syncState == .idle || syncState == .syncing {
                ProgressView()
                    .controlSize(.large)
            }
        } actions: {
            if syncState == .failed {
                PrimaryButton(title: L10n.InitialSetup.retry, action: startInitialSync)
                Button(L10n.InitialSetup.skip, action: skipInitialSync)
                    .frame(minHeight: 44)
            }
        }
        .animation(.default, value: syncState)
        .sensoryFeedback(trigger: syncState) { _, state in
            switch state {
            case .completed: return .success
            case .failed: return .error
            case .idle, .syncing: return nil
            }
        }
        .onAppear {
            startInitialSync()
        }
    }

    // MARK: - Content

    private var symbolName: String {
        switch syncState {
        case .idle, .syncing: return "arrow.clockwise.icloud"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var symbolColor: Color {
        switch syncState {
        case .idle, .syncing: return .accentColor
        case .completed: return .green
        case .failed: return .orange
        }
    }

    private var titleText: String {
        switch syncState {
        case .idle:
            return L10n.InitialSetup.title
        case .syncing:
            return L10n.InitialSetup.syncing
        case .completed:
            return L10n.InitialSetup.completed
        case .failed:
            return L10n.InitialSetup.failed
        }
    }
    
    private var subtitleText: String {
        switch syncState {
        case .idle:
            return L10n.InitialSetup.description
        case .syncing:
            return syncProgressText.isEmpty ? L10n.InitialSetup.syncingDescription : syncProgressText
        case .completed:
            return syncedAssetCount > 0
                ? L10n.InitialSetup.fetchedAssets(syncedAssetCount)
                : L10n.InitialSetup.completedDescription
        case .failed:
            return errorMessage ?? L10n.InitialSetup.failedDescription
        }
    }
    
    // MARK: - Actions
    
    private func startInitialSync() {
        syncState = .syncing
        syncProgressText = ""
        syncedAssetCount = 0
        errorMessage = nil
        
        logInfo("Starting initial setup sync", category: .sync)
        
        ServerAssetSyncService.shared.syncServerAssets(
            serverURL: settingsManager.activeServerURL,
            apiKey: settingsManager.apiKey,
            progressHandler: { [self] progress in
                handleSyncProgress(progress)
            }
        ) { result in
            switch result {
            case .success(let syncResult):
                self.syncedAssetCount = syncResult.totalAssets
                self.syncState = .completed
                logInfo("Initial setup sync completed: \(syncResult.totalAssets) assets", category: .sync)
                Task { @MainActor in
                    // Long enough to read the result; nothing here needs a decision.
                    try? await Task.sleep(for: .seconds(1.2))
                    proceedToOnboarding()
                }
                
            case .failure(let error):
                self.errorMessage = UserFacingError.message(for: error, context: .upload)
                self.syncState = .failed
                logError("Initial setup sync failed: \(error.localizedDescription)", category: .sync)
            }
        }
    }
    
    private func handleSyncProgress(_ progress: SyncProgress) {
        syncedAssetCount = progress.fetchedCount
        
        switch progress.phase {
        case .connecting:
            syncProgressText = L10n.InitialSetup.phaseConnecting
        case .fetchingUserInfo:
            syncProgressText = L10n.InitialSetup.phaseFetchingUserInfo
        case .fetchingAssets:
            if progress.fetchedCount > 0 {
                syncProgressText = L10n.InitialSetup.phaseFetchingAssets(progress.fetchedCount)
            } else {
                syncProgressText = L10n.InitialSetup.phaseFetchingAssetsInitial
            }
        case .processingAssets:
            syncProgressText = L10n.InitialSetup.phaseProcessingAssets(progress.fetchedCount)
        case .savingToDatabase:
            syncProgressText = L10n.InitialSetup.phaseSavingToDatabase
        }
    }
    
    private func proceedToOnboarding() {
        logInfo("Initial sync completed, proceeding to onboarding", category: .app)
        settingsManager.completeInitialSetup()
    }
    
    private func skipInitialSync() {
        logInfo("User skipped initial sync", category: .app)
        settingsManager.completeInitialSetup()
    }
}

#Preview {
    InitialSetupView()
        .environmentObject(SettingsManager())
}
