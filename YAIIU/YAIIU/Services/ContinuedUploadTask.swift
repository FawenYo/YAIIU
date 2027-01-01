import BackgroundTasks
import UIKit

/// Lets an upload the user started continue after they leave the app. iOS shows
/// its progress outside the app and lets the user stop it there.
@available(iOS 26.0, *)
@MainActor
final class ContinuedUploadTask {
    static let shared = ContinuedUploadTask()

    // Must match BGTaskSchedulerPermittedIdentifiers in Info.plist.
    nonisolated private static let identifier = "com.fawenyo.yaiiu.upload"
    private static let progressUnits: Int64 = 1_000

    private weak var uploads: UploadManager?
    private var onUnavailable: (@MainActor () -> Void)?
    private var task: BGContinuedProcessingTask?
    private var progressUpdates: Task<Void, Never>?

    /// iOS ends the app when an identifier is registered twice, so this runs once.
    private lazy var isRegistered = BGTaskScheduler.shared.register(
        forTaskWithIdentifier: Self.identifier, using: .main
    ) { task in
        MainActor.assumeIsolated {
            guard let task = task as? BGContinuedProcessingTask else { return }
            Self.shared.run(task)
        }
    }

    /// Call when the user starts an upload: iOS only accepts it from an app on screen.
    /// `onUnavailable` is called when the upload will stop once the user leaves the app.
    func begin(for uploads: UploadManager, onUnavailable: @escaping @MainActor () -> Void) {
        guard task == nil else { return }
        self.uploads = uploads
        self.onUnavailable = onUnavailable
        guard isRegistered else {
            logError("Continued upload task could not be registered", category: .upload)
            onUnavailable()
            return
        }
        let request = BGContinuedProcessingTaskRequest(
            identifier: Self.identifier, title: L10n.UploadProgress.uploading, subtitle: Self.subtitle(for: uploads)
        )
        request.strategy = .fail
        // The scheduler must not be asked on the main thread.
        Task.detached(priority: .userInitiated) {
            do {
                if #available(iOS 27.0, *) {
                    try await BGTaskScheduler.shared.submitTaskRequest(request)
                } else {
                    try BGTaskScheduler.shared.submit(request)
                }
            } catch {
                logWarning("Upload will not continue in the background: \(error)", category: .upload)
                await onUnavailable()
            }
        }
    }

    func finish(success: Bool) {
        progressUpdates?.cancel()
        progressUpdates = nil
        task?.setTaskCompleted(success: success)
        task = nil
    }

    private func run(_ task: BGContinuedProcessingTask) {
        // The upload can end before iOS starts the task.
        guard self.task == nil, let uploads, uploads.isUploading else {
            task.setTaskCompleted(success: true)
            return
        }
        logInfo("Upload continues when the app is left", category: .upload)
        self.task = task
        task.progress.totalUnitCount = Self.progressUnits
        task.expirationHandler = { Task { @MainActor in Self.shared.expire() } }
        // iOS ends tasks that seem stuck.
        progressUpdates = Task {
            while !Task.isCancelled {
                task.progress.completedUnitCount = Int64(uploads.overallProgress * Double(Self.progressUnits))
                task.updateTitle(L10n.UploadProgress.uploading, subtitle: Self.subtitle(for: uploads))
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Called when the user stops the upload from outside the app, or when iOS
    /// needs the resources. In the open app the upload goes on without the task.
    private func expire() {
        logInfo("Upload may no longer continue in the background", category: .upload)
        if UIApplication.shared.applicationState == .active {
            finish(success: false)
            onUnavailable?()
        } else {
            uploads?.pauseUpload()
        }
    }

    private static func subtitle(for uploads: UploadManager) -> String {
        L10n.UploadProgress.count(uploads.completedCount, uploads.totalCount)
    }
}
