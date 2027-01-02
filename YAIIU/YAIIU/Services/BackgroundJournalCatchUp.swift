import BackgroundTasks
import Foundation
import os
import Photos

/// Reads PhotoKit change history while the device charges, so the backlog does
/// not have to be read when the app opens. It only advances the change cursors;
/// hashing and uploading stay with the app and the upload extension.
enum BackgroundJournalCatchUp {
    // Must match BGTaskSchedulerPermittedIdentifiers in Info.plist.
    static let taskIdentifier = "com.fawenyo.yaiiu.journal-catch-up"

    private static let minimumInterval: TimeInterval = 60 * 60

    /// Call before the app finishes launching, as BGTaskScheduler requires.
    static func register() {
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskIdentifier, using: nil, launchHandler: run
        )
        if !registered {
            logError("Background catch-up task could not be registered", category: .app)
        }
    }

    /// Replaces any pending request. The system decides when, or whether, it runs.
    static func schedule() {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        let request = BGProcessingTaskRequest(identifier: taskIdentifier)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: minimumInterval)
        do {
            try BGTaskScheduler.shared.submit(request)
            logDebug("Background catch-up scheduled", category: .app)
        } catch {
            logWarning("Background catch-up could not be scheduled: \(error)", category: .app)
        }
    }

    private static func run(_ task: BGTask) {
        logInfo("Background catch-up started", category: .hash)
        let startedAt = Date()
        // The device may stay on charge for hours; keep the backlog short until morning.
        schedule()

        let expired = OSAllocatedUnfairLock(initialState: false)
        task.expirationHandler = { expired.withLock { $0 = true } }

        Task.detached(priority: .utility) {
            let manager = await MainActor.run { PhotoLibraryManager.shared }
            await ServerAssetVerificationGate.shared.acquire()
            // Opened meanwhile, the app continues without making the user wait.
            let caughtUp = manager.catchUpPhotoJournal(stopRequested: {
                expired.withLock { $0 } || !AppRuntimeState.shared.isInBackground
            })
            await ServerAssetVerificationGate.shared.release()

            let outcome = caughtUp ? "caught up" : expired.withLock { $0 } ? "stopped by the system" : "incomplete"
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
            logInfo("Background catch-up finished: \(outcome), elapsed=\(elapsed)s", category: .hash)
            task.setTaskCompleted(success: caughtUp)
        }
    }
}
