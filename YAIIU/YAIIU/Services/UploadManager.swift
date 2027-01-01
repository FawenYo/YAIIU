import CoreLocation
import Foundation
import Photos
import UIKit
import SwiftUI

enum UploadStatus: String {
    case pending = "pending"
    case preparing = "preparing"
    case uploading = "uploading"
    case processing = "processing"
    case completed = "completed"
    case failed = "failed"

    var description: String {
        return rawValue
    }

    var isActive: Bool {
        self == .preparing || self == .uploading || self == .processing
    }
}

@MainActor
class UploadItem: Identifiable, ObservableObject {
    let asset: PHAsset
    let localIdentifier: String
    let filename: String
    let isVideo: Bool
    let hasRAW: Bool
    
    @Published var status: UploadStatus = .pending {
        didSet { if status != oldValue { onStatusChange?() } }
    }
    @Published var progress: Double = 0.0
    @Published var errorMessage: String?
    
    var resourcesUploaded: [String: Bool] = [:]
    /// The queue header aggregates item statuses; it observes only the manager.
    var onStatusChange: (() -> Void)?
    var totalResources: Int = 0
    
    init(asset: PHAsset, filename: String, hasRAW: Bool) {
        self.asset = asset
        self.localIdentifier = asset.localIdentifier
        self.filename = filename
        self.isVideo = asset.mediaType == .video
        self.hasRAW = hasRAW
    }
    
    var statusText: String {
        switch status {
        case .pending:
            return L10n.UploadStatus.pending
        case .preparing:
            return L10n.UploadStatus.preparing
        case .uploading:
            return L10n.UploadStatus.uploading(Int(progress * 100))
        case .processing:
            return L10n.UploadStatus.processing
        case .completed:
            return L10n.UploadStatus.completed
        case .failed:
            return errorMessage ?? L10n.UploadStatus.failed
        }
    }
}

enum TimezoneGeocodingError: Error {
    case timeout
    case failed
}
private struct UploadPreparation: @unchecked Sendable {
    let resources: [PHAssetResource]
    let isLivePhoto: Bool
    let isFavorite: Bool
    let createdAt: Date
    let modifiedAt: Date
    let timezone: TimeZone?
    let iCloudId: String?
    let latitude: Double?
    let longitude: Double?
    /// Captured before any resource bytes are read: an edit that lands later
    /// leaves the tag older than the bytes, which never matches on reuse.
    let adjustmentVersion: String
}

/// One-shot hand-off of a paired video's Immich ID from its response callback
/// to the producer that uploads the still next.
private final class PairedVideoResponse: @unchecked Sendable {
    private let lock = NSLock()
    private var result: String??
    private var waiter: CheckedContinuation<String?, Never>?

    func resolve(_ id: String?) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = .some(id)
        let waiter = waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: id)
    }

    func value() async -> String? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}
struct PreparedUploadQueue: @unchecked Sendable {
    let entries: [(asset: PHAsset, filename: String, hasRAW: Bool, resourceCount: Int)]
    let skippedCount: Int
}



private class ResponseTracker {
    private let lock = NSLock()
    private var completedCount = 0
    private var isFinished = false
    private let totalCount: Int
    private let onAllCompleted: () -> Void
    private let onError: (Error) -> Void

    init(totalCount: Int, onAllCompleted: @escaping () -> Void, onError: @escaping (Error) -> Void) {
        self.totalCount = totalCount
        self.onAllCompleted = onAllCompleted
        self.onError = onError
    }

    func markCompleted() {
        lock.lock()
        defer { lock.unlock() }

        guard !isFinished else { return }

        completedCount += 1
        if completedCount == totalCount {
            isFinished = true
            onAllCompleted()
        }
    }

    func markFailed(error: Error) {
        lock.lock()
        defer { lock.unlock() }

        guard !isFinished else { return }

        isFinished = true
        onError(error)
    }
}

/// An asset may still await Immich's response after all of its bytes have been
/// transferred. A one-shot permit lets that response wait continue without
/// occupying an upload transfer slot.
private final class UploadTransferPermit: @unchecked Sendable {
    private let budget: ResourceBudget
    private let lock = NSLock()
    private var isReleased = false

    init(budget: ResourceBudget) { self.budget = budget }

    func release() {
        lock.lock()
        let shouldRelease = !isReleased
        isReleased = true
        lock.unlock()
        if shouldRelease { budget.release(1) }
    }
}

@MainActor
class UploadManager: ObservableObject {
    @Published var uploadQueue: [UploadItem] = []
    @Published var isUploading: Bool = false
    /// The running upload stops when the user leaves the app.
    @Published private(set) var stopsInBackground = false
    /// Changes when uploaded photos should be compared with the server's list again.
    @Published private(set) var finishedRuns = 0
    @Published var uploadedCount: Int = 0
    
    private let photoLibraryManager = PhotoLibraryManager.shared
    private var uploadTask: Task<Void, Never>?
    private var isPaused: Bool = false
    /// Identifies the newest run; an older one that is still draining must stop.
    private var currentRun = 0
    
    // Two slots for transferring bytes; separately bound the number of
    // in-flight requests waiting for Immich to acknowledge processing.
    private let maxInFlightUploads = 8
    private let transferBudget = ResourceBudget(limit: 2)
    
    var completedCount: Int {
        uploadQueue.filter { $0.status == .completed }.count
    }
    
    var totalCount: Int {
        uploadQueue.count
    }

    var failedCount: Int {
        uploadQueue.filter { $0.status == .failed }.count
    }
    
    var overallProgress: Double {
        guard totalCount > 0 else { return 0 }
        let completed = Double(completedCount)
        let uploadingItems = uploadQueue.filter { $0.status.isActive }
        let uploadingProgress = uploadingItems.reduce(0.0) { $0 + $1.progress } / Double(max(1, totalCount))
        return (completed / Double(totalCount)) + uploadingProgress
    }

    /// The queue as listed: what needs attention, what is running, what waits, what is done.
    var listedItems: [UploadItem] {
        var failed: [UploadItem] = []
        var active: [UploadItem] = []
        var pending: [UploadItem] = []
        var completed: [UploadItem] = []
        for item in uploadQueue {
            switch item.status {
            case .failed: failed.append(item)
            case .preparing, .uploading, .processing: active.append(item)
            case .pending: pending.append(item)
            case .completed: completed.append(item)
            }
        }
        return failed + active + pending + completed
    }
    
    init() {
        logDebug("UploadManager initialized", category: .upload)
        loadUploadedCountAsync()
    }
    
    private func loadUploadedCountAsync() {
        DatabaseManager.shared.getUploadedCountAsync { [weak self] count in
            self?.uploadedCount = count
            logDebug("Loaded uploaded count: \(count)", category: .upload)
        }
    }
    
    func isAssetUploaded(_ localIdentifier: String) -> Bool {
        return DatabaseManager.shared.isAnyResourceUploaded(localIdentifier: localIdentifier)
    }
    
    func uploadAssets(_ assets: [PHAsset]) {
        logInfo("Preparing \(assets.count) assets for upload queue", category: .upload)
        let queuedIdentifiers = Set(
            uploadQueue.lazy
                .filter { $0.status != .completed }
                .map(\.localIdentifier)
        )

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var entries = [(asset: PHAsset, filename: String, hasRAW: Bool, resourceCount: Int)]()
            entries.reserveCapacity(assets.count)
            var skippedCount = 0

            for asset in assets {
                autoreleasepool {
                    guard !queuedIdentifiers.contains(asset.localIdentifier) else {
                        skippedCount += 1
                        return
                    }
                    let resources = PhotoLibraryManager.shared.getUploadableResources(for: asset)
                    let hasRAW = resources.contains { PhotoLibraryManager.shared.isRAWResource($0) }
                    let filename = resources.first.map { $0.resolvedFilename() } ?? "unknown"
                    entries.append((asset, filename, hasRAW, resources.count))
                }
            }
            // Diagnostic only: batch database reads and cap per-asset disk logs
            // so Select All does not delay queue creation for thousands of assets.
            if !entries.isEmpty {
                let identifiers = entries.map { $0.asset.localIdentifier }
                if let cached = DatabaseManager.shared.cachedHashIdentifiers(for: identifiers) {
                    let cachedCount = entries.reduce(0) { count, entry in
                        count + (cached.contains(entry.asset.localIdentifier) ? 1 : 0)
                    }
                    logDebug(
                        "Upload hash cache preflight: total=\(entries.count), cached=\(cachedCount), missing=\(entries.count - cachedCount)",
                        category: .hash
                    )
                    for entry in entries.prefix(10) {
                        let isCached = cached.contains(entry.asset.localIdentifier)
                        logDebug(
                            "Upload hash cache preflight: asset=\(entry.asset.localIdentifier), cached=\(isCached)",
                            category: .hash
                        )
                    }
                } else {
                    logWarning("Upload hash cache preflight unavailable", category: .hash)
                }
            }
            let prepared = PreparedUploadQueue(entries: entries, skippedCount: skippedCount)

            await MainActor.run {
                let addedCount = self.appendPreparedUploads(prepared)

                logInfo(
                    "Upload queue updated: added \(addedCount), skipped \(prepared.skippedCount + prepared.entries.count - addedCount), total \(self.uploadQueue.count)",
                    category: .upload
                )
                if !self.isUploading, addedCount > 0 {
                    self.startUpload()
                }
            }
        }
    }

    /// Recheck the current queue after background preparation, including items
    /// committed by another preparation task in the meantime.
    @discardableResult
    func appendPreparedUploads(_ prepared: PreparedUploadQueue) -> Int {
        var queuedIdentifiers = Set(
            uploadQueue.lazy.filter { $0.status != .completed }.map(\.localIdentifier)
        )
        var newItems: [UploadItem] = []
        newItems.reserveCapacity(prepared.entries.count)

        for entry in prepared.entries {
            autoreleasepool {
                // PHAsset synthesizes an Objective-C string for this property.
                // Read it once per entry, never inside a scan of the queue.
                let identifier = entry.asset.localIdentifier
                guard queuedIdentifiers.insert(identifier).inserted else { return }
                let item = UploadItem(asset: entry.asset, filename: entry.filename, hasRAW: entry.hasRAW)
                item.totalResources = entry.resourceCount
                item.onStatusChange = { [weak self] in self?.objectWillChange.send() }
                newItems.append(item)
            }
        }

        // Publish only the final array; per-item mutations repeatedly copy and
        // notify observers of an increasingly large @Published collection.
        if !newItems.isEmpty {
            uploadQueue.append(contentsOf: newItems)
        }
        return newItems.count
    }
    
    func startUpload() {
        guard !isUploading else {
            logDebug("Upload already in progress, ignoring startUpload call", category: .upload)
            return
        }
        
        logInfo("Starting upload process", category: .upload)
        startRun()
        if #available(iOS 26.0, *) {
            stopsInBackground = false
            ContinuedUploadTask.shared.begin(for: self) { [weak self] in self?.stopsInBackground = true }
        } else {
            stopsInBackground = true
        }
    }

    private func startRun() {
        isUploading = true
        isPaused = false
        setIdleTimerDisabled(true)
        
        currentRun &+= 1
        let run = currentRun
        let previousRun = uploadTask
        uploadTask = Task {
            // A paused run still finishes its in-flight requests. Starting over
            // the same items before it ends would upload them twice.
            await previousRun?.value
            await processUploadQueueParallel(run: run)
        }
    }
    
    func pauseUpload() {
        logInfo("Upload paused", category: .upload)
        isPaused = true
        endUpload(success: false)
        // Requests on their way can keep the run itself going for a long time.
        finishedRuns &+= 1
    }

    private func endUpload(success: Bool) {
        isUploading = false
        setIdleTimerDisabled(false)
        if #available(iOS 26.0, *) {
            ContinuedUploadTask.shared.finish(success: success)
        }
    }
    
    func resumeUpload() {
        if !isUploading && !uploadQueue.filter({ $0.status == .pending || $0.status == .failed }).isEmpty {
            logInfo("Resuming upload", category: .upload)
            startUpload()
        }
    }
    
    private func shouldStop(run: Int) -> Bool {
        isPaused || run != currentRun || Task.isCancelled
    }

    private func processUploadQueueParallel(run: Int) async {
        guard !shouldStop(run: run) else { return }
        let settingsManager = SettingsManager()
        let serverURL = settingsManager.activeServerURL
        let apiKey = settingsManager.apiKey
        
        guard !serverURL.isEmpty && !apiKey.isEmpty else {
            logWarning("Cannot process upload queue: server URL or API key is empty", category: .upload)
            endUpload(success: false)
            finishedRuns &+= 1
            return
        }
        
        let pendingItems = uploadQueue.filter { $0.status != .completed }
        logInfo("Processing upload queue: \(pendingItems.count) items pending", category: .upload)
        
        var successCount = 0
        var failCount = 0
        
        let transferBudget = self.transferBudget
        await withTaskGroup(of: (UploadItem, Bool).self) { group in
            var activeCount = 0
            var index = 0
            let itemsToUpload = uploadQueue.filter { $0.status != .completed }
            
            while index < itemsToUpload.count || activeCount > 0 {
                if shouldStop(run: run) {
                    logInfo("Upload run stopped", category: .upload)
                    group.cancelAll()
                    break
                }
                
                while activeCount < maxInFlightUploads && index < itemsToUpload.count {
                    if shouldStop(run: run) { break }
                    
                    let item = itemsToUpload[index]
                    index += 1
                    
                    if item.status == .completed { continue }
                    
                    activeCount += 1
                    
                    group.addTask {
                        // The response task remains active until Immich responds.
                        // Release the transfer budget once its producer has sent
                        // all resources, so another asset may start immediately.
                        guard await transferBudget.acquire(1) else {
                            return (item, false)
                        }
                        let permit = UploadTransferPermit(budget: transferBudget)
                        if Task.isCancelled {
                            permit.release()
                            return (item, false)
                        }

                        await MainActor.run {
                            item.status = .preparing
                            item.progress = 0
                        }
                        logDebug("Starting upload for: \(item.filename)", category: .upload)

                        do {
                            try await self.uploadItem(
                                item, serverURL: serverURL, apiKey: apiKey,
                                onTransferFinished: { permit.release() }
                            )
                            return (item, true)
                        } catch {
                            logError("Upload failed for \(item.filename): \(error.localizedDescription)", category: .upload)
                            await MainActor.run {
                                if error is CancellationError {
                                    item.status = .pending
                                } else {
                                    item.status = .failed
                                    item.errorMessage = UserFacingError.message(for: error, context: .upload)
                                }
                            }
                            return (item, false)
                        }
                    }
                }
                
                if let (item, success) = await group.next() {
                    activeCount -= 1

                    if success {
                        successCount += 1
                        logInfo("Upload successful: \(item.filename)", category: .upload)

                        // Status will be set to .completed by responseHandler after all responses received
                        await MainActor.run {
                            item.progress = 1.0
                        }
                    } else {
                        failCount += 1
                    }
                }
            }
        }
        
        logInfo("Upload queue processing complete: \(successCount) succeeded, \(failCount) failed", category: .upload)
        if successCount > 0 {
            DatabaseManager.shared.getUploadedCountAsync { [weak self] count in
                self?.uploadedCount = count
            }
            Task {
                let serverSyncSucceeded = await syncServerAssets(settingsManager)
                finishedRuns &+= 1
                guard serverSyncSucceeded else { return }
                await AlbumSyncService.shared.syncIfEnabled()
            }
        } else {
            finishedRuns &+= 1
        }
        
        await MainActor.run {
            uploadQueue.removeAll { $0.status == .completed }
            // A paused upload has already ended.
            guard run == currentRun, !isPaused else { return }
            // Preparations finishing while this run was active appended items
            // outside its snapshot; pick them up instead of leaving them pending.
            if uploadQueue.contains(where: { $0.status == .pending }) {
                logInfo("Queue received new items during upload; restarting processing", category: .upload)
                startRun()
            } else {
                endUpload(success: failedCount == 0)
            }
        }
    }
    
    private func syncServerAssets(_ settingsManager: SettingsManager) async -> Bool {
        guard !settingsManager.activeServerURL.isEmpty, !settingsManager.apiKey.isEmpty else { return false }
        return await withCheckedContinuation { continuation in
            ServerAssetSyncService.shared.syncServerAssets(
                serverURL: settingsManager.activeServerURL,
                apiKey: settingsManager.apiKey
            ) { result in
                if case .success = result {
                    continuation.resume(returning: true)
                } else {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    private func uploadItem(
        _ item: UploadItem,
        serverURL: String,
        apiKey: String,
        onTransferFinished: @escaping @Sendable () -> Void
    ) async throws {
        let asset = item.asset
        let localIdentifier = item.localIdentifier
        let metadata = await Task.detached(priority: .userInitiated) {
            let adjustmentVersion = PhotoAssetAdjustmentVersion.make(for: asset)
            var resources = PhotoLibraryManager.shared.getUploadableResources(for: asset)
            // Immich links a Live Photo when the still is uploaded with the
            // paired video's asset ID, so the video must be uploaded first.
            let isLivePhoto = asset.mediaSubtypes.contains(.photoLive)
            if isLivePhoto {
                let isVideo = { Self.getResourceType(for: $0) == "video" }
                resources = resources.filter(isVideo) + resources.filter { !isVideo($0) }
            }
            // Timezone only affects EXIF rewrites of JPEG/PNG; skip geocoding otherwise.
            let needsTimezone = resources.contains {
                ImageTimezoneMetadata.canRewrite(
                    filename: PhotoLibraryManager.shared.getFilename(for: $0),
                    mimeType: PhotoLibraryManager.shared.getMimeType(for: $0)
                )
            }
            let timezone = needsTimezone ? await Self.getTimezone(for: asset) : nil
            return UploadPreparation(
                resources: resources,
                isLivePhoto: isLivePhoto,
                isFavorite: asset.isFavorite,
                createdAt: asset.creationDate ?? Date(),
                modifiedAt: asset.modificationDate ?? Date(),
                timezone: timezone,
                iCloudId: Self.getCloudIdentifier(for: asset),
                latitude: asset.location?.coordinate.latitude,
                longitude: asset.location?.coordinate.longitude,
                adjustmentVersion: adjustmentVersion
            )
        }.value
        let resources = metadata.resources
        let totalResources = resources.count

        guard totalResources > 0 else {
            onTransferFinished()
            logWarning("No uploadable resources found for: \(item.filename)", category: .upload)
            throw ImmichAPIError.uploadFailed(reason: "No uploadable resources for \(item.filename)")
        }

        logDebug("Uploading \(totalResources) resource(s) for: \(item.filename)", category: .upload)

        // Use continuation to wait for all responses
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let responseTracker = ResponseTracker(totalCount: totalResources) { [weak item] in
                Task { @MainActor in
                    item?.status = .completed
                    HashManager.shared.markUploaded(localIdentifier)
                    // The queue must observe .completed before its worker exits;
                    // otherwise the final cleanup can race this UI update.
                    continuation.resume()
                }
            } onError: { error in
                continuation.resume(throwing: error)
            }

            Task.detached(priority: .userInitiated) { [weak item] in
                // The resource producer, not the server-response waiter, owns
                // the transfer permit until the final resource is dispatched.
                defer { onTransferFinished() }
                guard let item else {
                    enum UploadError: Error { case itemDeallocated }
                    responseTracker.markFailed(error: UploadError.itemDeallocated)
                    return
                }
                var livePhotoVideoId: String?
                for (index, resource) in resources.enumerated() {
                    let resourceType = Self.getResourceType(for: resource)
                    let filename = PhotoLibraryManager.shared.getFilename(for: resource)
                    let mimeType = PhotoLibraryManager.shared.getMimeType(for: resource)
                    let deviceAssetId = "\(item.localIdentifier)-\(resourceType)-\(filename)"
                    let currentIndex = index
                    let isLastResource = (index + 1 == totalResources)
                    let pairedVideoResponse = metadata.isLivePhoto && resourceType == "video"
                        ? PairedVideoResponse() : nil
                    let linkedVideoId = resourceType == "raw" ? nil : livePhotoVideoId

                    await MainActor.run {
                        // Each resource (including RAW partners) has its own
                        // preparation phase before URLSession starts sending.
                        if item.status != .failed && item.status != .completed {
                            item.status = .preparing
                        }
                    }

                    do {
                        _ = try await ImmichAPIService.shared.uploadResourceNonBlocking(
                            resource: resource,
                            filename: filename,
                            mimeType: mimeType,
                            deviceAssetId: deviceAssetId,
                            createdAt: metadata.createdAt,
                            modifiedAt: metadata.modifiedAt,
                            isFavorite: metadata.isFavorite,
                            serverURL: serverURL,
                            apiKey: apiKey,
                            timezone: metadata.timezone,
                            iCloudId: metadata.iCloudId,
                            latitude: metadata.latitude,
                            longitude: metadata.longitude,
                            adjustmentTime: PhotoAssetAdjustmentVersion
                                .adjustmentTimestamp(of: metadata.adjustmentVersion)?.date,
                            livePhotoVideoId: linkedVideoId,
                            progressHandler: { progress in
                                let baseProgress = Double(currentIndex) / Double(totalResources)
                                let resourceProgress = progress / Double(totalResources)
                                // URLSession progress is delivered via DispatchQueue.main by ImmichAPIService.
                                MainActor.assumeIsolated {
                                    item.progress = baseProgress + resourceProgress
                                }
                            },
                            onTransferStarted: {
                                Task { @MainActor in
                                    if item.status == .preparing {
                                        item.status = .uploading
                                    }
                                }
                            },
                            responseHandler: { result, uploadedFileSize in
                                switch result {
                                case .success(let response):
                                    DatabaseManager.shared.recordUploadedAsset(
                                        localIdentifier: localIdentifier,
                                        resourceType: resourceType,
                                        filename: filename,
                                        immichId: response.id,
                                        fileSize: uploadedFileSize,
                                        isDuplicate: response.isDuplicate,
                                        isFavorite: metadata.isFavorite
                                    )
                                    // A duplicate keeps its old fields; LivePhotoLinkService links it later.
                                    if let linkedVideoId, !response.isDuplicate {
                                        DatabaseManager.shared.recordLivePhotoLink(
                                            localIdentifier: localIdentifier,
                                            stillId: response.id,
                                            videoId: linkedVideoId
                                        )
                                    }
                                    responseTracker.markCompleted()
                                    pairedVideoResponse?.resolve(response.id)
                                case .failure(let error):
                                    responseTracker.markFailed(error: error)
                                    pairedVideoResponse?.resolve(nil)
                                }
                            }
                        )
                    } catch {
                        responseTracker.markFailed(error: error)
                        break
                    }
                    if let pairedVideoResponse {
                        // Holds the transfer slot until Immich assigns the video ID;
                        // the still cannot be linked without it.
                        livePhotoVideoId = await pairedVideoResponse.value()
                        if livePhotoVideoId == nil { break }
                    }

                    await MainActor.run {
                        item.resourcesUploaded[resourceType] = true
                        item.progress = Double(currentIndex + 1) / Double(totalResources)
                        if isLastResource && item.status == .uploading {
                            item.status = .processing
                        }
                    }
                }
            }
        }
    }
    
    nonisolated private static func getResourceType(for resource: PHAssetResource) -> String {
        let uti = resource.uniformTypeIdentifier.lowercased()
        if ["raw-image", "dng", "arw", "cr2", "cr3", "nef", "raf", "orf", "rw2"].contains(where: uti.contains) {
            return "raw"
        }
        if resource.type == .alternatePhoto {
            return "raw"
        }
        if uti.contains("video") || uti.contains("movie") || uti.contains("mp4") || uti.contains("quicktime")
            || resource.type == .video || resource.type == .fullSizeVideo {
            return "video"
        }
        if resource.type == .photo || resource.type == .fullSizePhoto {
            if uti.contains("heic") || uti.contains("heif") { return "heic" }
            if uti.contains("png") { return "png" }
            return "jpeg"
        }
        return "primary"
    }

    func retryFailedItems() {
        let failedCount = uploadQueue.filter { $0.status == .failed }.count
        logInfo("Retrying \(failedCount) failed items", category: .upload)

        for item in uploadQueue where item.status == .failed {
            item.status = .pending
            item.progress = 0
            item.errorMessage = nil
        }

        if !isUploading {
            startUpload()
        }
    }
    
    func clearCompletedItems() {
        let completedCount = uploadQueue.filter { $0.status == .completed }.count
        logDebug("Clearing \(completedCount) completed items", category: .upload)
        uploadQueue.removeAll { $0.status == .completed }
    }
    
    func clearAllItems() {
        logInfo("Clearing all upload items", category: .upload)
        uploadTask?.cancel()
        endUpload(success: false)
        uploadQueue.removeAll()
    }
    
    // MARK: - Idle Timer
    
    /// Prevent the screen from dimming while uploads are active.
    /// The system automatically re-enables the idle timer when the app terminates.
    private func setIdleTimerDisabled(_ disabled: Bool) {
        if Thread.isMainThread {
            UIApplication.shared.isIdleTimerDisabled = disabled
        } else {
            DispatchQueue.main.async {
                UIApplication.shared.isIdleTimerDisabled = disabled
            }
        }
    }
    
    // MARK: - iCloud Identifier
    
    nonisolated private static func getCloudIdentifier(for asset: PHAsset) -> String? {
        guard #available(iOS 16, *) else { return nil }
        let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: [asset.localIdentifier])
        guard let result = mappings[asset.localIdentifier] else { return nil }
        switch result {
        case .success(let cloudIdentifier):
            let cloudId = cloudIdentifier.stringValue
            return cloudId.hasSuffix(":") ? nil : cloudId
        case .failure:
            return nil
        }
    }

    nonisolated private static func getTimezone(for asset: PHAsset) async -> TimeZone {
        guard let location = asset.location else { return TimeZone.current }
        do {
            return try await withThrowingTaskGroup(of: TimeZone.self) { group in
                group.addTask {
                    let geocoder = CLGeocoder()
                    let placemarks = try await geocoder.reverseGeocodeLocation(location)
                    guard let timezone = placemarks.first?.timeZone else {
                        throw TimezoneGeocodingError.failed
                    }
                    return timezone
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                    throw TimezoneGeocodingError.timeout
                }
                guard let result = try await group.next() else { return TimeZone.current }
                group.cancelAll()
                return result
            }
        } catch {
            return TimeZone.current
        }
    }
}
