import CoreLocation
import CryptoKit
import ExtensionFoundation
import MapKit
import Network
import Photos
import UniformTypeIdentifiers
import os.lock

@main
enum BackgroundUploadExtensionEntryPoint {
    static func main() throws {
        if #available(iOS 27.0, *) {
            try BackgroundUploadExtension.main()
        } else {
            try LegacyBackgroundUploadExtension.main()
        }
    }
}

final class BackgroundUploadExtensionCore {
    private let cancelledState = OSAllocatedUnfairLock(initialState: false)
    private let settings = SharedSettings.shared
    private let database = BackgroundUploadDatabase.shared
    private let networkMonitor = NWPathMonitor()
    private let networkQueue = DispatchQueue(label: "com.yaiiu.background-upload.network")
    private let pathLock = NSLock()
    private var currentPath: NWPath?
    private var hasReceivedInitialPath = false
    private let appGroupID = "group.com.fawenyo.yaiiu"
    private lazy var creationRecovery = BackgroundUploadCreationRecovery(
        preferences: UserDefaults(suiteName: appGroupID)
    )
    private let immichAssetIDHeader = "x-yaiiu-immich-asset-id"

    private var isCancelled: Bool {
        cancelledState.withLock { $0 }
    }
    init() {
        networkMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.pathLock.lock()
            self.currentPath = path
            self.hasReceivedInitialPath = true
            self.pathLock.unlock()
        }
        networkMonitor.start(queue: networkQueue)
        logDebug("Initialized")
    }

    deinit {
        networkMonitor.cancel()
    }

    private func currentNetworkInterface() -> BackgroundUploadNetworkInterface {
        pathLock.lock()
        defer { pathLock.unlock() }
        guard hasReceivedInitialPath else { return .unknown }
        guard let path = currentPath, path.status == .satisfied else { return .unavailable }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        return .other
    }

    // MARK: - Upload Processing

    func process() -> PHBackgroundResourceUploadProcessingResult {
        resetCancellation()
        log("Processing background upload jobs...")
        guard !isCancelled else { return .processing }

        do {
            switch try processUploadJobs() {
            case .deferred, .remaining, .scheduled:
                return .processing
            case .completed:
                return .completed
            }
        } catch let error as NSError
            where error.domain == PHPhotosErrorDomain
            && error.code == PHPhotosError.limitExceeded.rawValue
        {
            logWarning("PhotoKit in-flight job limit exceeded; deferring new work")
            return .processing
        } catch {
            logError("Error: \(diagnosticError(error))")
            return .failure
        }
    }

    func notifyTermination() {
        cancelledState.withLock { $0 = true }
    }

    private func resetCancellation() {
        cancelledState.withLock { $0 = false }
    }

    private func processUploadJobs() throws -> NewUploadJobsResult {
        guard settings.isLoggedIn, settings.backgroundUploadEnabled else {
            logDebug("Skipping run: logged in=\(settings.isLoggedIn), background upload enabled=\(settings.backgroundUploadEnabled)")
            return .completed
        }

        guard let destinationIdentity = currentDestinationIdentity() else {
            logWarning("Skipping run: upload destination is unavailable")
            return .completed
        }
        if try database.ensureDestinationIdentity(destinationIdentity) {
            log("Upload destination identity changed or was initialized; restarting PhotoKit bootstrap discovery")
        }

        // Stage markers: the system can terminate the extension at any point
        // without a crash report; per-stage boundaries show how far a run got.
        var madeProgress = timeStage("reconcile") { reconcileTrackedJobs() > 0 }
        guard !isCancelled else { return .deferred }

        madeProgress = try timeStage("retry") { try retryFailedJobs() } || madeProgress
        guard !isCancelled else { return .deferred }

        let acknowledgement = try timeStage("acknowledge") { try acknowledgeCompletedJobs() }
        madeProgress = acknowledgement.acknowledged || madeProgress
        guard !isCancelled else { return .deferred }

        madeProgress = timeStage("cancel") { cancelRedundantJobs() } || madeProgress
        guard !isCancelled else { return .deferred }

        let result = try timeStage("create") { try createNewUploadJobs(interface: currentNetworkInterface()) }
        guard result == .completed else { return result }

        // Unacknowledged terminal jobs still consume the job limit; request another
        // invocation instead of entering monitoring mode.
        if acknowledgement.pending { return .deferred }

        return madeProgress || hasJobsInFlight() ? .scheduled : .completed
    }

    private func timeStage<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let started = Date()
        var succeeded = false
        defer {
            let elapsed = Date().timeIntervalSince(started)
            let outcome = succeeded ? "succeeded" : "failed"
            let line = "Stage \(name) \(outcome) in \(String(format: "%.1f", elapsed))s"
            if !succeeded { logWarning(line) } else if elapsed > 1 { log(line) } else { logDebug(line) }
        }
        logDebug("Stage \(name) starting")
        let result = try body()
        succeeded = true
        return result
    }

    private func hasJobsInFlight() -> Bool {
        guard #available(iOS 26.5, *) else { return false }
        return PHAssetResourceUploadJob.fetchJobs(action: .process, options: nil).count > 0
    }

    // In-flight jobs that are redundant (uploaded through another path), untracked, or
    // stuck since well before this device last had upload conditions occupy the PhotoKit
    // job limit forever if never released. Cancellation auto-acknowledges them, freeing
    // capacity for new work.
    private func cancelRedundantJobs() -> Bool {
        guard #available(iOS 26.5, *) else { return false }
        let library = PHPhotoLibrary.shared()
        let jobs = PHAssetResourceUploadJob.fetchJobs(action: .process, options: nil)
        guard jobs.count > 0 else { return false }

        let trackedAges = database.getTrackedJobAges()
        let staleCutoff = Date().addingTimeInterval(-staleJobAgeLimit)
        var cancelledAny = false

        for i in 0..<jobs.count where !isCancelled {
            let job = jobs.object(at: i)
            let identity = identity(for: job)
            let key = identity.map { "\($0.assetLocalIdentifier)||\($0.resourceType)" }

            let reason: String
            if let identity {
                if !jobTargetsCurrentDestination(job) {
                    reason = "upload destination changed"
                } else if database.isResourceUploaded(
                    assetId: identity.assetLocalIdentifier,
                    resourceType: identity.resourceType
                ) {
                    reason = "already uploaded through another path"
                } else if let createdAt = key.flatMap({ trackedAges[$0] }), createdAt < staleCutoff {
                    reason = "stuck in flight since \(createdAt)"
                } else if let key, !trackedAges.keys.contains(key) {
                    reason = "untracked by the app database"
                } else {
                    continue
                }
            } else {
                reason = "unresolvable identity"
            }

            var requested = false
            var applied = false
            do {
                try library.performChangesAndWait {
                    guard let request = PHAssetResourceUploadJobChangeRequest(for: job) else { return }
                    request.cancel()
                    requested = true
                }
                applied = requested
            } catch {
                logError("Failed to cancel job \(job.localIdentifier): \(error.localizedDescription)")
            }
            guard applied else {
                logWarning("No change request or transaction for job \(job.localIdentifier); leaving bookkeeping intact")
                continue
            }
            cancelledAny = true
            logWarning("Cancelled in-flight job \(job.localIdentifier): \(reason)")
            // Delete the tracking row outright: a completed row would block the
            // replacement job's upsert, and any non-deleted row keeps the resource
            // classified as inflight. Rediscovery (unless genuinely uploaded) then
            // recreates the job.
            if let identity {
                database.deleteTrackedJob(
                    assetId: identity.assetLocalIdentifier,
                    resourceType: identity.resourceType
                )
            }
        }
        return cancelledAny
    }

    // Drops locally tracked jobs that no longer exist in PhotoKit. Without this, rows
    // left by crashes or library churn keep their assets permanently skipped by
    // fetchPendingResources.
    private func reconcileTrackedJobs() -> Int {
        guard #available(iOS 26.5, *) else { return 0 }
        var liveKeys = Set<String>()
        var trackedKeys = database.getInflightJobKeys()
        var adoptedCount = 0
        let actions: [PHAssetResourceUploadJob.Action] = [.process, .acknowledge, .retry]
        for action in actions {
            let jobs = PHAssetResourceUploadJob.fetchJobs(action: action, options: nil)
            for i in 0..<jobs.count {
                let job = jobs.object(at: i)
                guard let identity = identity(for: job) else { continue }
                let key = "\(identity.assetLocalIdentifier)||\(identity.resourceType)"
                liveKeys.insert(key)

                // PhotoKit can commit a job before the extension persists its
                // tracking row. Adopt it rather than cancelling it as untracked.
                guard !trackedKeys.contains(key),
                      jobTargetsCurrentDestination(job),
                      !database.isResourceUploaded(
                        assetId: identity.assetLocalIdentifier,
                        resourceType: identity.resourceType
                      ) else { continue }
                database.createOrUpdateJob(
                    assetId: identity.assetLocalIdentifier,
                    resourceType: identity.resourceType,
                    filename: identity.filename,
                    status: .uploading
                )
                database.markResourcePresent(
                    assetId: identity.assetLocalIdentifier,
                    resourceType: identity.resourceType
                )
                trackedKeys.insert(key)
                adoptedCount += 1
            }
        }
        if adoptedCount > 0 {
            log("Recovered \(adoptedCount) PhotoKit upload job(s) missing from local tracking")
        }
        let removed = database.pruneTrackedJobs(
            liveKeys: liveKeys,
            createdBefore: Date().addingTimeInterval(-30 * 60)
        )
        if removed > 0 {
            logDebug("Pruned \(removed) tracked jobs absent from PhotoKit")
        }
        return removed + adoptedCount
    }


    // MARK: - Job Management

    private func retryFailedJobs() throws -> Bool {
        var retriedAny = false
        let library = PHPhotoLibrary.shared()
        let jobs = PHAssetResourceUploadJob.fetchJobs(
            action: .retry,
            options: nil
        )
        if jobs.count > 0 {
            logDebug("Retryable jobs: \(jobs.count)")
        }

        for i in 0..<jobs.count where !isCancelled {
            let job = jobs.object(at: i)
            let errorDescription = jobErrorDescription(job)

            guard identity(for: job) != nil else {
                logWarning("Skipping retry for job \(job.localIdentifier): asset identity unavailable")
                continue
            }

            // acknowledgeCompletedJobs acknowledges these in this same run, which
            // leaves the resource rediscoverable for the current destination.
            guard jobTargetsCurrentDestination(job) else {
                logDebug("Not retrying job \(job.localIdentifier): upload destination changed")
                continue
            }

            // Apple: acknowledge instead of retrying permanent server or authentication failures.
            if #available(iOS 26.4, *), let error = job.error as? URLError,
               error.code == .badServerResponse || error.code == .userAuthenticationRequired {
                logWarning("Not retrying job \(job.localIdentifier): permanent failure \(errorDescription)")
                continue
            }

            // A retry resends PhotoKit's original resource. Preserve the original
            // metadata/version headers and only refresh transport settings; rebuilding
            // from the current PHAsset would make a stale resource look current.
            guard let destination = buildRetryDestination(for: job) else {
                logWarning("Skipping retry for job \(job.localIdentifier): destination unavailable")
                continue
            }

            logWarning("Retrying failed upload job \(job.localIdentifier): \(errorDescription)")
            var requested = false
            do {
                try library.performChangesAndWait {
                    guard let request = PHAssetResourceUploadJobChangeRequest(for: job) else { return }
                    request.retry(destination: destination)
                    requested = true
                }
                retriedAny = retriedAny || requested
            } catch {
                logError("Failed to retry job \(job.localIdentifier): \(error.localizedDescription)")
            }
        }
        return retriedAny
    }

    private func acknowledgeCompletedJobs() throws -> (acknowledged: Bool, pending: Bool) {
        let library = PHPhotoLibrary.shared()
        let jobs = PHAssetResourceUploadJob.fetchJobs(
            action: .acknowledge,
            options: nil
        )
        if jobs.count > 0 {
            logDebug("Acknowledgeable jobs: \(jobs.count)")
        }

        var appliedCount = 0
        for i in 0..<jobs.count where !isCancelled {
            let job = jobs.object(at: i)
            let succeeded = job.state == .succeeded
            // PhotoKit drops the job record once acknowledged.
            let failureDescription = succeeded ? nil : jobErrorDescription(job)
            let identity = identity(for: job)
            if identity == nil {
                logWarning("Could not resolve identity for completed job \(job.localIdentifier); acknowledging without recording")
            }

            let currentAsset: PHAsset?
            if succeeded, let identity {
                currentAsset = currentAssetIfJobMatches(job, identity: identity)
                if currentAsset == nil {
                    logWarning("Completed job \(job.localIdentifier) targets an older asset version; acknowledging without recording")
                }
            } else {
                currentAsset = nil
            }
            let currentVersionSucceeded = currentAsset != nil

            // Capture response data before acknowledging; acknowledgement removes the
            // job from PhotoKit tracking and its fields may become unavailable after.
            let immichId: String?
            if currentVersionSucceeded, #available(iOS 26.4, *),
               let value = job.responseHeaderFields?[immichAssetIDHeader],
               UUID(uuidString: value) != nil {
                immichId = value
            } else {
                immichId = currentVersionSucceeded ? "unknown" : nil
            }

            // Persist a successful upload before releasing the PhotoKit job; the write
            // is idempotent, while a termination between commit and record would lose
            // the upload's durable record.
            if currentVersionSucceeded, let identity, let currentAsset {
                let adjustmentVersion = PhotoAssetAdjustmentVersion.make(for: currentAsset)
                database.recordUploadedAsset(
                    assetId: identity.assetLocalIdentifier,
                    resourceType: identity.resourceType,
                    filename: identity.filename,
                    immichId: immichId ?? "unknown",
                    fileSize: 0,
                    isDuplicate: false,
                    adjustmentVersion: adjustmentVersion,
                    marksAssetOnServer: !Self.isLivePhotoVideo(
                        resourceType: identity.resourceType, asset: currentAsset
                    )
                )
                SharedSettings.shared.lastBackgroundUploadAt = Date()
            }

            var requested = false
            var applied = false
            do {
                try library.performChangesAndWait {
                    guard let request = PHAssetResourceUploadJobChangeRequest(for: job) else { return }
                    request.acknowledge()
                    requested = true
                }
                applied = requested
            } catch {
                logError("Failed to acknowledge job \(job.localIdentifier): \(error.localizedDescription)")
            }
            guard applied else {
                logWarning("No change request or transaction for job \(job.localIdentifier); leaving it acknowledged later")
                continue
            }
            appliedCount += 1

            guard let identity else { continue }
            if currentVersionSucceeded {
                database.markJobStatus(
                    assetId: identity.assetLocalIdentifier,
                    resourceType: identity.resourceType,
                    status: .completed
                )
                log("Acknowledged successful upload: \(identity.filename)")
            } else {
                // Delete the tracking row so the resource is immediately rediscoverable;
                // this also covers a successful job for an older asset version.
                database.deleteTrackedJob(
                    assetId: identity.assetLocalIdentifier,
                    resourceType: identity.resourceType
                )
                if succeeded {
                    logWarning("Acknowledged stale successful upload: \(identity.filename)")
                } else {
                    logWarning("Acknowledged failed upload: \(identity.filename) (\(failureDescription ?? "unknown error"))")
                }
            }
        }
        return (appliedCount > 0, appliedCount < jobs.count)
    }
    private enum NewUploadJobsResult {
        case completed
        case deferred
        case remaining
        case scheduled
    }

    private func createNewUploadJobs(
        interface: BackgroundUploadNetworkInterface
    ) throws -> NewUploadJobsResult {
        switch interface {
        case .unknown:
            logDebug("Deferring new background upload jobs because network path is unknown")
            return .remaining
        case .cellular where !settings.allowCellularBackgroundUpload:
            logDebug("Deferring new background upload jobs because cellular data is disabled")
            return .remaining
        case .unavailable:
            logDebug("Deferring new background upload jobs because network is unavailable")
            return .remaining
        default:
            guard BackgroundUploadPolicy.canCreateNewJobs(
                allowCellular: settings.allowCellularBackgroundUpload,
                interface: interface
            ) else {
                return .remaining
            }
        }

        let capacity = uploadJobCapacity()
        guard capacity > 0 else {
            logDebug("PhotoKit job limit already reached; waiting for acknowledgements before creating new jobs")
            return .remaining
        }

        let persistentMode: Bool
        var ingestionIncomplete = false
        var bootstrapTokenData: Data?

        if database.loadChangeToken() != nil {
            let ingestion = try timeStage("create.ingest") { try ingestPersistentChanges() }
            switch ingestion {
            case .ready:
                persistentMode = true
            case .requiresBootstrap:
                // Apple requires a full re-sync after persistent history expires or
                // can no longer provide complete details. Do that on the next pass.
                return .remaining
            case .partial:
                // Changes read so far are already queued. Upload them now: a long
                // journal can take several runs, and those can be a day apart.
                persistentMode = true
                ingestionIncomplete = true
            case .cancelled:
                return .deferred
            }
        } else {
            persistentMode = false
            // Keep the original bootstrap checkpoint across every partial scan. Assets
            // edited after an early pass must remain newer than this same checkpoint
            // so persistent history can replay them after the full scan completes.
            if let savedBootstrapToken = try database.loadBootstrapToken() {
                bootstrapTokenData = savedBootstrapToken
            } else {
                let tokenData = try archiveChangeToken(PHPhotoLibrary.shared().currentChangeToken)
                try database.saveBootstrapToken(tokenData)
                bootstrapTokenData = tokenData
                logDebug("Captured durable PhotoKit bootstrap checkpoint")
            }
        }

        let discovery: DiscoveryResult
        if persistentMode {
            discovery = try timeStage("create.delta-discovery") {
                try fetchQueuedResources(
                    limit: max(capacity * 2, 20), ingestionIncomplete: ingestionIncomplete
                )
            }
            logDebug("Delta discovery found \(discovery.resources.count) pending resources")
        } else {
            // Initial sync / recovery only. Normal invocations never enumerate the
            // whole photo library once a persistent change token has been established.
            discovery = timeStage("create.bootstrap-discovery") {
                fetchPendingResources(limit: max(capacity * 2, 20))
            }
            logDebug("Bootstrap discovery found \(discovery.resources.count) pending resources (complete scan: \(discovery.complete))")
        }

        if !persistentMode {
            // Bootstrap candidates must become durable before the persistent change
            // checkpoint is advanced. Include currently tracked in-flight assets too:
            // they may have been created by an earlier build and can later fail or be
            // cancelled after the full scan starts skipping them.
            var bootstrapAssetIds = Set(discovery.resources.map(\.assetLocalIdentifier))
            for key in database.getInflightJobKeys() {
                if let separator = key.range(of: "||") {
                    bootstrapAssetIds.insert(String(key[..<separator.lowerBound]))
                }
            }
            try database.enqueueAssets(bootstrapAssetIds)

            if discovery.complete, let bootstrapTokenData {
                // Every outstanding bootstrap asset is now represented by the durable
                // queue, so it is safe to switch to persistent-delta mode even if job
                // creation below is interrupted or an existing job later fails.
                try database.promoteBootstrapToken(bootstrapTokenData)
                log("Established PhotoKit persistent change checkpoint from the original bootstrap checkpoint")
            }
        }

        guard !discovery.resources.isEmpty else {
            if persistentMode {
                return discovery.complete ? .completed : .remaining
            }
            return discovery.complete ? .completed : .remaining
        }
        let resources = discovery.resources
        // Keep an asset's resources in the same batch: splitting a JPEG/raw asset lets
        // the first success's asset-wide server bookkeeping hide the sibling that was
        // never scheduled.
        var grouped: [[PHAssetResource]] = []
        var groupIndexByAsset: [String: Int] = [:]
        for resource in resources {
            if let index = groupIndexByAsset[resource.assetLocalIdentifier] {
                grouped[index].append(resource)
            } else {
                groupIndexByAsset[resource.assetLocalIdentifier] = grouped.count
                grouped.append([resource])
            }
        }
        var batch: [PHAssetResource] = []
        for group in grouped {
            guard batch.count + group.count <= capacity else {
                // Keep scanning: a later, smaller whole asset may still fit the
                // remaining capacity while the oversized group defers.
                continue
            }
            batch.append(contentsOf: group)
        }
        guard !batch.isEmpty else {
            logDebug("Remaining pending assets need more capacity than available; deferring whole groups")
            return .remaining
        }
        // An incomplete discovery scan (limit or time budget hit) means unscheduled
        // resources remain beyond what this batch was built from.
        let truncated = batch.count < resources.count || !discovery.complete
        if batch.count < resources.count {
            logDebug("Capped new jobs to \(batch.count) of \(resources.count) pending to respect job limit")
        }

        // Resolve timezones only for the capped batch; geocoding the whole pending
        // list per run would repeat library-wide work on every batch.
        let timezones = captureTimezones(for: batch)
        guard !isCancelled else { return .deferred }

        // Prepare PhotoKit metadata and requests outside the change transaction;
        // do not perform nested PhotoKit reads or SQLite writes in its block.
        let preparedJobs: [PreparedUploadJob] = batch.compactMap { resource in
            guard !isCancelled,
                  let destination = buildDestination(
                    for: resource,
                    timezone: timezones[resource.assetLocalIdentifier] ?? TimeZone.current,
                    purpose: .newJob
                  ) else { return nil }
            return PreparedUploadJob(
                resource: resource,
                destination: destination,
                identity: JobIdentity(
                    assetLocalIdentifier: resource.assetLocalIdentifier,
                    resourceType: resourceTypeString(for: resource),
                    filename: resource.resolvedFilename()
                )
            )
        }
        guard !isCancelled else { return .deferred }
        guard !preparedJobs.isEmpty else { return .remaining }
        let skippedResources = preparedJobs.count < batch.count

        do {
            let committed = try submitUploadJobs(preparedJobs)
            recordCreatedJobs(committed)
            guard !committed.isEmpty else { return .deferred }
            return truncated || skippedResources || committed.count < preparedJobs.count
                ? .remaining : .scheduled
        } catch {
            let nsError = error as NSError
            logError(
                "PhotoKit batch creation failed for \(preparedJobs.count) resource(s): "
                    + diagnosticError(error)
            )
            // Returning .failure preserves PhotoKit's post-processing state, where
            // new jobs are rejected with -1. Yield .processing once so the system
            // can resume processing; keep every resource pending until a commit.
            if creationRecovery.requestRetry(after: nsError) {
                logWarning("Deferring job creation once after PhotoKit internal error; requesting processing-state recovery")
                return .deferred
            }
            // The job limit needs acknowledgement, not more creation attempts.
            // Only isolate the ambiguous PhotoKit internal error (-1).
            guard nsError.domain == PHPhotosErrorDomain,
                  nsError.code == -1,
                  preparedJobs.count > 1 else { throw error }

            // Limit fallback transactions to protect the extension's runtime.
            // Keep RAW/JPEG siblings in the same per-asset transaction.
            let isolatedGroups = BackgroundUploadPolicy.isolationGroups(
                preparedJobs,
                maxGroups: 8,
                assetIdentifier: { $0.identity.assetLocalIdentifier }
            )
            var committedCount = 0
            var failedGroups = 0
            for group in isolatedGroups where !isCancelled {
                do {
                    let committed = try submitUploadJobs(group)
                    recordCreatedJobs(committed)
                    committedCount += committed.count
                    logDebug(
                        "PhotoKit isolated creation succeeded for asset "
                            + "\(group[0].identity.assetLocalIdentifier)"
                    )
                } catch {
                    let nsError = error as NSError
                    if nsError.domain == PHPhotosErrorDomain,
                       nsError.code == PHPhotosError.limitExceeded.rawValue {
                        throw error
                    }
                    failedGroups += 1
                    let filenames = group.map { $0.identity.filename }.joined(separator: ", ")
                    logError(
                        "PhotoKit isolated creation failed for [\(filenames)] "
                            + "asset=\(group[0].identity.assetLocalIdentifier): "
                            + diagnosticError(error)
                    )
                }
            }
            guard !isCancelled else { return .deferred }
            // Avoid re-invocation loops if all retry transactions failed.
            guard committedCount > 0 else { throw error }
            log("Recovered \(committedCount) upload job(s) via isolated creation")
            return failedGroups > 0 || committedCount < preparedJobs.count || truncated
                || skippedResources ? .remaining : .scheduled
        }
    }

    private struct PreparedUploadJob {
        let resource: PHAssetResource
        let destination: URLRequest
        let identity: JobIdentity
    }

    /// Only submit PhotoKit change requests in the transaction. If the system
    /// cancels processing, return only requests that were actually submitted.
    private func submitUploadJobs(_ jobs: [PreparedUploadJob]) throws -> [PreparedUploadJob] {
        var requested = [PreparedUploadJob]()
        try PHPhotoLibrary.shared().performChangesAndWait {
            for job in jobs where !self.isCancelled {
                self.logDebug("Creating upload job for resource: \(job.identity.filename)")
                if #available(iOS 26.4, *) {
                    let request = PHAssetResourceUploadJobChangeRequest.creationRequestForJob(
                        destination: job.destination,
                        resource: job.resource
                    )
                    if let identifier = request.placeholderForCreatedAssetResourceUploadJob?.localIdentifier {
                        self.logDebug("PhotoKit upload job placeholder: \(identifier)")
                    }
                } else {
                    PHAssetResourceUploadJobChangeRequest.createJob(
                        destination: job.destination,
                        resource: job.resource
                    )
                }
                requested.append(job)
            }
        }
        return requested
    }

    /// If terminated between PhotoKit commit and SQLite bookkeeping, the
    /// next reconcile pass adopts the already-created jobs.
    private func recordCreatedJobs(_ jobs: [PreparedUploadJob]) {
        if !jobs.isEmpty { creationRecovery.recordSuccessfulCreation() }
        for job in jobs {
            database.createOrUpdateJob(
                assetId: job.identity.assetLocalIdentifier,
                resourceType: job.identity.resourceType,
                filename: job.identity.filename,
                status: .uploading
            )
            database.markResourcePresent(
                assetId: job.identity.assetLocalIdentifier,
                resourceType: job.identity.resourceType
            )
        }
    }

    private func diagnosticError(_ error: Error) -> String {
        let nsError = error as NSError
        let underlying = (nsError.userInfo[NSUnderlyingErrorKey] as? NSError)
            .map { "\($0.domain)(\($0.code)): \($0.localizedDescription)" } ?? "none"
        // Never dump userInfo values; they may include authenticated requests.
        let keys = nsError.userInfo.keys.sorted().joined(separator: ",")
        return "\(nsError.domain)(\(nsError.code)): \(nsError.localizedDescription); "
            + "reason=\(nsError.localizedFailureReason ?? "none"); "
            + "underlying=\(underlying); userInfoKeys=[\(keys)]"
    }

    // MARK: - Persistent Photo Library Changes

    private enum PersistentChangeIngestionResult {
        case ready
        case requiresBootstrap
        case cancelled
        // Stopped on the time budget; committed changes are kept and the next
        // run resumes from the saved token.
        case partial
    }

    // A library-wide update (for example after an iOS update) can produce
    // thousands of persistent changes. Ingesting them in one run outlives the
    // extension's execution budget, and the system kills it without a crash report.
    private let ingestTimeBudget: TimeInterval = 15

    // The system can end a run at any time, so commit at least this often.
    private let ingestCommitInterval: TimeInterval = 2

    private func archiveChangeToken(_ token: PHPersistentChangeToken) throws -> Data {
        try NSKeyedArchiver.archivedData(
            withRootObject: token,
            requiringSecureCoding: true
        )
    }

    private func unarchiveChangeToken(_ data: Data) -> PHPersistentChangeToken? {
        try? NSKeyedUnarchiver.unarchivedObject(
            ofClass: PHPersistentChangeToken.self,
            from: data
        )
    }

    private struct IngestionTotals {
        var changes = 0
        var commits = 0
        var inserted = 0
        var updated = 0
        var deleted = 0
        var retainedVersions = 0
        var invalidatedVersions = 0
        var foregroundCandidates = 0
        var foregroundSkipped = 0
        var foregroundCursorAdvances = 0
        var readElapsed: TimeInterval = 0
        var stateElapsed: TimeInterval = 0
        var commitElapsed: TimeInterval = 0
    }

    private enum ReplayOutcome {
        case finished
        case stoppedOnBudget
        case cancelled
        case cursorMoved
        // A window holds an updated asset PhotoKit cannot resolve; nothing in
        // that window was committed.
        case unresolvedUpdate
    }

    /// Copies PhotoKit's durable change history into our app-group queue. Each
    /// window of changes and its last token are committed in one SQLite transaction,
    /// so termination can cause replay but can never cause a skipped asset.
    private func ingestPersistentChanges() throws -> PersistentChangeIngestionResult {
        guard var tokenData = database.loadChangeToken(),
              let token = unarchiveChangeToken(tokenData) else {
            database.clearChangeToken()
            logWarning("Persistent change token could not be decoded; scheduling bootstrap reconciliation")
            return .requiresBootstrap
        }

        let deadline = Date().addingTimeInterval(ingestTimeBudget)
        var totals = IngestionTotals()
        defer { logIngestion(totals) }

        do {
            var outcome = try replayChanges(
                since: token, tokenData: &tokenData, coalescing: true, deadline: deadline, totals: &totals
            )
            if case .unresolvedUpdate = outcome, let resumeToken = unarchiveChangeToken(tokenData) {
                // Go change by change to keep everything before the unresolved one.
                logDebug("Persistent change window has an unresolved update; replaying it one change at a time")
                outcome = try replayChanges(
                    since: resumeToken, tokenData: &tokenData, coalescing: false, deadline: deadline, totals: &totals
                )
            }
            if isCancelled { return .cancelled }

            switch outcome {
            case .finished:
                return .ready
            case .cancelled:
                return .cancelled
            case .cursorMoved:
                // The app replayed this range in lockstep and already applied
                // the background effects. Resume from its cursor next run.
                logDebug("Persistent change cursor advanced by the app; stopping this ingestion pass")
                return .ready
            case .stoppedOnBudget:
                logWarning("Persistent change ingestion reached its time budget; resuming next run")
                return .partial
            case .unresolvedUpdate:
                throw ingestionFailure()
            }
        } catch let error as NSError
            where error.domain == PHPhotosErrorDomain
            && (
                error.code == PHPhotosError.persistentChangeTokenExpired.rawValue
                || error.code == PHPhotosError.persistentChangeDetailsUnavailable.rawValue
            )
        {
            database.clearChangeToken()
            logWarning("Persistent PhotoKit history is no longer complete; falling back to bootstrap reconciliation")
            return .requiresBootstrap
        }
    }

    private func ingestionFailure() -> NSError {
        NSError(
            domain: "com.fawenyo.yaiiu.background-upload",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Failed to atomically persist PhotoKit change history"]
        )
    }

    /// Commits changes after `token`, moving `tokenData` to the last committed one.
    private func replayChanges(
        since token: PHPersistentChangeToken,
        tokenData: inout Data,
        coalescing: Bool,
        deadline: Date,
        totals: inout IngestionTotals
    ) throws -> ReplayOutcome {
        var window = PhotoChangeWindow()
        var windowStartedAt = Date()
        var readAny = false
        var stoppedOnBudget = false

        // Returns the outcome that ends the replay, or nil once committed.
        func commitWindow() throws -> ReplayOutcome? {
            guard let nextTokenData = try window.serializedTokenData() else { return nil }
            let stateStartedAt = Date()
            let range = window.journalRange(states: fetchStates(for: window.affectedIdentifiers))
            totals.stateElapsed += Date().timeIntervalSince(stateStartedAt)

            guard range.hasVersionEvidenceForEveryUpdate else {
                if !coalescing {
                    let unresolved = range.updatedIdentifiers.filter { range.states[$0]?.adjustmentVersion == nil }
                    logWarning("Persistent change has \(unresolved.count) unresolved updated asset(s); retrying next run: \(unresolved.sorted().prefix(5).joined(separator: ", "))")
                }
                return .unresolvedUpdate
            }

            let commitStartedAt = Date()
            let result = database.commitPersistentChange(
                insertedAssetIds: range.insertedIdentifiers,
                updatedAssetIds: range.updatedIdentifiers,
                deletedAssetIds: range.deletedIdentifiers,
                assetStates: range.states,
                expectedTokenData: tokenData,
                tokenData: nextTokenData,
                allowsForegroundLockstep:
                    PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
            )
            totals.commitElapsed += Date().timeIntervalSince(commitStartedAt)

            switch result {
            case .committed(let summary):
                tokenData = nextTokenData
                totals.changes += window.changeCount
                totals.commits += 1
                totals.inserted += range.insertedIdentifiers.count
                totals.updated += range.updatedIdentifiers.count
                totals.deleted += range.deletedIdentifiers.count
                totals.retainedVersions += summary.retainedVersions
                totals.invalidatedVersions += summary.invalidatedVersions
                totals.foregroundCandidates += summary.foregroundCandidatesQueued
                totals.foregroundSkipped += summary.foregroundVerifiedSkipped
                if summary.advancedForegroundCursor { totals.foregroundCursorAdvances += 1 }
                window.reset()
                windowStartedAt = Date()
                return nil
            case .cursorMoved:
                return .cursorMoved
            case .failed:
                throw ingestionFailure()
            }
        }

        let changes = try PHPhotoLibrary.shared().fetchPersistentChanges(since: token).makeIterator()
        while true {
            if isCancelled { return .cancelled }
            // Always commit at least one change so every run makes progress.
            if readAny && Date() >= deadline {
                stoppedOnBudget = true
                break
            }
            let readStartedAt = Date()
            guard let change = changes.next() else { break }
            let details = try change.changeDetails(for: .asset)
            let deleted = details.deletedLocalIdentifiers
            let updated = details.updatedLocalIdentifiers
            let affected = details.insertedLocalIdentifiers.union(updated).subtracting(deleted)
            totals.readElapsed += Date().timeIntervalSince(readStartedAt)
            readAny = true

            if window.requiresFlushBefore(adding: affected), let outcome = try commitWindow() {
                return outcome
            }
            window.append(affected: affected, updated: updated, deleted: deleted, token: change.changeToken)
            if !coalescing || window.shouldFlush
                || Date().timeIntervalSince(windowStartedAt) >= ingestCommitInterval,
               let outcome = try commitWindow() {
                return outcome
            }
        }
        if let outcome = try commitWindow() { return outcome }
        return stoppedOnBudget ? .stoppedOnBudget : .finished
    }

    /// PhotoKit can report metadata or iCloud storage state as updates. Read
    /// current versions without downloading original resources. Inserted assets are
    /// included so a lockstep commit can also record their hidden state.
    private func fetchStates(for identifiers: Set<String>) -> [String: PhotoAssetChangeState] {
        let identifiers = Array(identifiers)
        var states: [String: PhotoAssetChangeState] = [:]
        let options = PHFetchOptions.includingAllBurstAssets()
        options.includeHiddenAssets = true
        options.wantsIncrementalChangeDetails = false
        for start in stride(from: 0, to: identifiers.count, by: 300) {
            autoreleasepool {
                let end = min(start + 300, identifiers.count)
                PHAsset.fetchAssets(
                    withLocalIdentifiers: Array(identifiers[start..<end]),
                    options: options
                ).enumerateObjects { asset, _, _ in
                    autoreleasepool {
                        states[asset.localIdentifier] = PhotoAssetChangeState(
                            localIdentifier: asset.localIdentifier,
                            isHidden: asset.isHidden,
                            isBurstFrame: asset.isNonRepresentativeBurstFrame,
                            modificationDate: asset.modificationDate,
                            adjustmentVersion: PhotoAssetAdjustmentVersion.make(for: asset)
                        )
                    }
                }
            }
        }
        return states
    }

    private func logIngestion(_ totals: IngestionTotals) {
        guard totals.changes > 0 else { return }
        func seconds(_ value: TimeInterval) -> String { String(format: "%.1fs", value) }
        log(
            "Persistent changes: \(totals.changes) batch(es) in \(totals.commits) commit(s), "
                + "\(totals.inserted) inserted, \(totals.updated) updated "
                + "(\(totals.retainedVersions) cached versions retained, "
                + "\(totals.invalidatedVersions) invalidated/unknown), \(totals.deleted) deleted; "
                + "foreground pending candidates=\(totals.foregroundCandidates), "
                + "verified updates skipped=\(totals.foregroundSkipped), "
                + "foreground cursor advanced=\(totals.foregroundCursorAdvances); "
                + "read=\(seconds(totals.readElapsed)), states=\(seconds(totals.stateElapsed)), "
                + "sqlite=\(seconds(totals.commitElapsed))"
        )
    }

    // MARK: - Resource Discovery
    private struct DiscoveryResult {
        let resources: [PHAssetResource]
        // False when the scan stopped on the count limit or time budget; the
        // caller must treat work as still pending rather than exhausted.
        let complete: Bool
    }

    // Per-run wall-clock budget for library discovery; the system kills the
    // extension without a crash report when a run overruns its execution budget.
    private let discoveryTimeBudget: TimeInterval = 20

    // A library-wide PhotoKit update (for example after an iOS update) can leave
    // most of the library queued. The per-asset scan below reaches only a few
    // hundred of the oldest rows per run, so drop rows already settled on the
    // server in bulk first, in the same order.
    private let queuePruneTimeBudget: TimeInterval = 8
    private let queuePruneBatchSize = 1000

    // Ingestion that ran out of time already used most of the run.
    private let discoveryTimeBudgetAfterPartialIngestion: TimeInterval = 8
    private let queuePruneTimeBudgetAfterPartialIngestion: TimeInterval = 3

    private func pruneQueuedAssetsOnServer(timeBudget: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeBudget)
        var cursor: (enqueuedAt: Double, assetId: String)?
        var removed = 0
        while !isCancelled, Date() < deadline {
            let candidates = try database.getQueuedAssetsOnServer(after: cursor, limit: queuePruneBatchSize)
            guard let last = candidates.last else { break }
            cursor = (last.enqueuedAt, last.assetId)

            var foundIds = Set<String>()
            var livePhotoIds = Set<String>()
            PHAsset.fetchAssets(
                withLocalIdentifiers: candidates.map(\.assetId), options: .includingAllBurstAssets()
            ).enumerateObjects { asset, _, _ in
                foundIds.insert(asset.localIdentifier)
                if asset.mediaSubtypes.contains(.photoLive) {
                    livePhotoIds.insert(asset.localIdentifier)
                }
            }

            // A Live Photo's hash covers only its still. Keep it for the paired
            // video check when YAIIU uploaded part of it; otherwise it was uploaded
            // elsewhere together with its video.
            let settled = Set(candidates.lazy
                .filter { foundIds.contains($0.assetId) }
                .filter { !livePhotoIds.contains($0.assetId) || !$0.hasUploadReceipt }
                .map(\.assetId))
            try database.removeQueuedAssets(settled)
            removed += settled.count
        }
        if removed > 0 {
            log("Removed \(removed) queued asset(s) already on the server")
        }
    }

    /// Resolves only assets captured by PhotoKit persistent history. The queue entry
    /// remains until every uploadable resource is confirmed uploaded, making retries
    /// idempotent without returning to a full-library scan. While journal changes
    /// remain unread the result is never complete, so the system runs us again.
    private func fetchQueuedResources(limit: Int, ingestionIncomplete: Bool) throws -> DiscoveryResult {
        try pruneQueuedAssetsOnServer(
            timeBudget: ingestionIncomplete ? queuePruneTimeBudgetAfterPartialIngestion : queuePruneTimeBudget
        )
        let scanLimit = max(limit * 2, 50)
        let queuedIds = try database.getQueuedAssetIds(limit: scanLimit + 1)
        let hasMoreQueuedAssets = queuedIds.count > scanLimit
        let assetIds = Array(queuedIds.prefix(scanLimit))
        guard !assetIds.isEmpty else {
            return DiscoveryResult(resources: [], complete: !ingestionIncomplete)
        }

        let inflightKeys = database.getInflightJobKeys()
        let fullyOnServer = database.getAllAssetsOnServer()
        let partial = database.getPartialServerCopyAssets()
        let fetchResult = PHAsset.fetchAssets(
            withLocalIdentifiers: assetIds, options: .includingAllBurstAssets()
        )

        var foundIds = Set<String>()
        var pending = [PHAssetResource]()
        var stoppedEarly = false
        var zeroResourceAssetIds = Set<String>()
        let deadline = Date().addingTimeInterval(
            ingestionIncomplete ? discoveryTimeBudgetAfterPartialIngestion : discoveryTimeBudget
        )

        fetchResult.enumerateObjects { asset, _, stop in
            if self.isCancelled || Date() >= deadline {
                stoppedEarly = true
                stop.pointee = true
                return
            }

            foundIds.insert(asset.localIdentifier)

            guard asset.mediaType == .image || asset.mediaType == .video else {
                self.database.removeQueuedAsset(asset.localIdentifier)
                return
            }

            // The still's receipt marks the asset on server, but its paired video
            // is a separate job that may still fail; keep checking the video. A Live
            // Photo without any YAIIU receipt was uploaded elsewhere with its video.
            let isLivePhoto = asset.mediaSubtypes.contains(.photoLive)
            let stillOnServer = fullyOnServer.contains(asset.localIdentifier)
            if stillOnServer
                && (!isLivePhoto || !self.database.isAnyResourceUploaded(assetId: asset.localIdentifier)) {
                self.database.removeQueuedAsset(asset.localIdentifier)
                return
            }

            let allResources = PHAssetResource.assetResources(for: asset)
            let resources = allResources.filter(self.shouldUpload)
            let resourceAvailabilityUnknown = allResources.isEmpty
            var assetHasOutstandingWork = false
            var assetPending = [PHAssetResource]()

            for resource in resources {
                let type = self.resourceTypeString(for: resource)
                let key = "\(asset.localIdentifier)||\(type)"

                if inflightKeys.contains(key) {
                    assetHasOutstandingWork = true
                    continue
                }

                let copyOnServer = type == "raw"
                    ? partial.rawConfirmed.contains(asset.localIdentifier)
                    : (stillOnServer && type != "video")
                        || partial.primaryConfirmed.contains(asset.localIdentifier)
                if copyOnServer {
                    continue
                }

                if self.database.isResourceUploaded(
                    assetId: asset.localIdentifier,
                    resourceType: type
                ) {
                    continue
                }

                assetHasOutstandingWork = true
                assetPending.append(resource)
            }
            pending.append(contentsOf: self.oneLivePhotoVideo(assetPending, asset: asset))

            if !assetHasOutstandingWork && !resourceAvailabilityUnknown {
                self.database.removeQueuedAsset(asset.localIdentifier)
            }
            if resourceAvailabilityUnknown {
                zeroResourceAssetIds.insert(asset.localIdentifier)
                self.logDebug(
                    "Delta discovery retained queued asset without uploadable resources: asset=\(asset.localIdentifier)"
                )
            }

            // Finish the current asset so JPEG/RAW siblings stay together, then stop
            // before resolving another queued asset once we have enough candidates.
            if pending.count >= limit {
                stoppedEarly = true
                stop.pointee = true
            }
        }

        // Unresolvable identifiers (iCloud restore, library sync) and assets without
        // resources stay queued until Photos resolves them or reports a deletion.
        // Rotate them behind other work but do not keep the run incomplete: that
        // returns .processing without progress instead of letting the system enter
        // monitoring mode for library changes.
        let notActionableAssetIds = Set(assetIds).subtracting(foundIds).union(zeroResourceAssetIds)
        if !notActionableAssetIds.isEmpty {
            try database.deferQueuedAssets(notActionableAssetIds)
            logDebug("Delta discovery deferred \(notActionableAssetIds.count) queued asset(s) PhotoKit cannot act on yet")
        }

        return DiscoveryResult(
            resources: pending,
            // Queue rows covered by live PhotoKit jobs are filtered by the DB query.
            complete: !stoppedEarly && !hasMoreQueuedAssets && !ingestionIncomplete
        )
    }

    private func fetchPendingResources(limit: Int) -> DiscoveryResult {
        let skip = database.getAllAssetsOnServer()
        let partial = database.getPartialServerCopyAssets()
        let inflightKeys = database.getInflightJobKeys()

        let opts = PHFetchOptions.includingAllBurstAssets()
        opts.sortDescriptors = [
            NSSortDescriptor(key: "creationDate", ascending: false)
        ]

        let allAssets = PHAsset.fetchAssets(with: .image, options: opts)
        let allVideos = PHAsset.fetchAssets(with: .video, options: opts)
        logDebug("Discovery: \(allAssets.count) image, \(allVideos.count) video assets")

        var pending = [PHAssetResource]()
        var scanned = 0
        var stoppedEarly = false
        let scanStart = Date()
        let scanDeadline = scanStart.addingTimeInterval(discoveryTimeBudget)
        var lastProgressLog = scanStart

        // Logs BEFORE the per-asset PHAssetResource.assetResources call: a hung
        // fetch shows up as progress stopping at a specific scanned count.
        let collect: (PHAsset) -> Void = { asset in
            scanned += 1
            if Date().timeIntervalSince(lastProgressLog) >= 2 {
                lastProgressLog = Date()
                self.logDebug("Discovery progress: scanned \(scanned), found \(pending.count) pending")
            }
            let resources = PHAssetResource.assetResources(for: asset)
            var assetPending = [PHAssetResource]()
            for r in resources where self.shouldUpload(r) {
                let type = self.resourceTypeString(for: r)
                let key = "\(asset.localIdentifier)||\(type)"
                if inflightKeys.contains(key) { continue }
                // Partially-synced assets (e.g. primary confirmed by checksum, raw
                // never uploaded): filter each copy by its own server state so the
                // missing copy is (re)scheduled without reuploading the confirmed one.
                let copyOnServer = type == "raw"
                    ? partial.rawConfirmed.contains(asset.localIdentifier)
                    : partial.primaryConfirmed.contains(asset.localIdentifier)
                if copyOnServer { continue }
                if !self.database.isResourceUploaded(
                    assetId: asset.localIdentifier,
                    resourceType: type
                ) {
                    assetPending.append(r)
                }
            }
            pending.append(contentsOf: self.oneLivePhotoVideo(assetPending, asset: asset))
        }

        let enumerate: (PHFetchResult<PHAsset>) -> Void = { fetchResult in
            fetchResult.enumerateObjects { asset, _, stop in
                if self.isCancelled || pending.count >= limit || Date() >= scanDeadline {
                    stoppedEarly = true
                    stop.pointee = true
                    return
                }
                guard !skip.contains(asset.localIdentifier) else { return }
                collect(asset)
            }
        }
        enumerate(allAssets)
        if !stoppedEarly { enumerate(allVideos) }

        let elapsed = Date().timeIntervalSince(scanStart)
        logDebug("Discovery collected \(pending.count) pending resources in \(String(format: "%.1f", elapsed))s (complete: \(!stoppedEarly))")
        return DiscoveryResult(resources: pending, complete: !stoppedEarly)
    }


    // MARK: - Server Communication

    private func currentUploadURL() -> URL? {
        guard !settings.serverURL.isEmpty else { return nil }
        return URL(string: "\(settings.serverURL)/api/assets/background")
    }

    private func currentDestinationIdentity() -> String? {
        guard let url = currentUploadURL(), !settings.apiKey.isEmpty else { return nil }
        let material = "\(url.absoluteString)\u{0}\(settings.apiKey)"
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func jobTargetsCurrentDestination(_ job: PHAssetResourceUploadJob) -> Bool {
        guard let currentURL = currentUploadURL(),
              let jobURL = job.destination.url,
              jobURL == currentURL else { return false }
        return job.destination.value(forHTTPHeaderField: "Authorization")
            == "Bearer \(settings.apiKey)"
    }

    private func buildRetryDestination(for job: PHAssetResourceUploadJob) -> URLRequest? {
        guard let url = currentUploadURL(), !settings.apiKey.isEmpty else { return nil }
        var request = job.destination
        request.url = url
        request.httpMethod = "POST"
        request.allowsCellularAccess = BackgroundUploadPolicy.allowsCellularAccess(
            for: .retry,
            allowCellular: settings.allowCellularBackgroundUpload
        )
        request.setValue("Bearer \(settings.apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func buildDestination(
        for resource: PHAssetResource,
        timezone: TimeZone,
        purpose: BackgroundUploadPolicy.RequestPurpose = .retry
    ) -> URLRequest? {
        guard let url = currentUploadURL(), !settings.apiKey.isEmpty else {
            return nil
        }

        guard let asset = fetchAsset(for: resource) else {
            logWarning("Could not fetch asset for resource: \(resource.originalFilename), skipping upload")
            return nil
        }
        let resolvedFilename = resource.resolvedFilename(using: asset)

        let created = asset.creationDate ?? Date()
        let modified = asset.modificationDate ?? Date()
        let isFavorite = asset.isFavorite

        let timezone = timezone
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withTimeZone]
        fmt.timeZone = timezone

        var req = URLRequest(url: url)
        req.allowsCellularAccess = BackgroundUploadPolicy.allowsCellularAccess(
            for: purpose,
            allowCellular: settings.allowCellularBackgroundUpload
        )
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(settings.apiKey)", forHTTPHeaderField: "Authorization")

        let headerFilename = UploadFilenameHeader.encode(resolvedFilename)
        let deviceAssetId =
            "\(resource.assetLocalIdentifier)-\(resourceTypeString(for: resource))-\(headerFilename)"
        req.setValue(deviceAssetId, forHTTPHeaderField: "X-Device-Asset-Id")
        req.setValue("ios-fawenyo-yaiiu", forHTTPHeaderField: "X-Device-Id")
        req.setValue(
            fmt.string(from: created),
            forHTTPHeaderField: "X-File-Created-At"
        )
        req.setValue(
            fmt.string(from: modified),
            forHTTPHeaderField: "X-File-Modified-At"
        )
        // This header is only for matching an acknowledged upload to the
        // exact PhotoKit asset version. Keep the API's ISO8601 header unchanged.
        req.setValue(
            PhotoAssetVersionPolicy.uploadVersionHeader(for: asset.modificationDate),
            forHTTPHeaderField: "X-YAIIU-Asset-Version"
        )
        req.setValue(isFavorite ? "true" : "false", forHTTPHeaderField: "X-Is-Favorite")
        req.setValue(headerFilename, forHTTPHeaderField: "X-Filename")
        req.setValue(
            UploadFilenameHeader.encoding,
            forHTTPHeaderField: UploadFilenameHeader.encodingField
        )
        req.setValue(
            mimeType(for: resource),
            forHTTPHeaderField: "X-Content-Type"
        )
        req.setValue(
            ImageTimezoneOffsetFormatter.string(for: timezone.secondsFromGMT(for: created)),
            forHTTPHeaderField: "X-Timezone-Offset"
        )
        
        let iCloudId = getCloudIdentifier(for: asset)
        // Read before PhotoKit reads the bytes; an edit that lands later
        // leaves this time older than the bytes, which never matches.
        let adjustmentVersion = PhotoAssetAdjustmentVersion.make(for: asset)
        // An edited asset's original holds the unedited bytes, so its metadata
        // must state the unedited version rather than the current edit.
        let isSupersededOriginal = Self.isSupersededOriginal(resource, of: asset)
        let adjustmentDate = isSupersededOriginal
            ? nil
            : PhotoAssetAdjustmentVersion.adjustmentTimestamp(of: adjustmentVersion)?.date
        logDebug(
            "Adjustment for \(resolvedFilename) (\(resourceTypeString(for: resource)), "
                + "purpose=\(purpose)): version=\(adjustmentVersion), "
                + "supersededOriginal=\(isSupersededOriginal), "
                + "hasAdjustments=\(asset.hasAdjustments), iCloudId=\(iCloudId != nil), "
                + "modified=\(fmt.string(from: modified)), "
                + "header=\(adjustmentDate.map { fmt.string(from: $0) } ?? "none")"
        )
        if let iCloudId {
            req.setValue(iCloudId, forHTTPHeaderField: "X-iCloud-Id")
            if let adjustmentDate {
                req.setValue(fmt.string(from: adjustmentDate), forHTTPHeaderField: "X-Adjustment-Time")
            }
        }
        
        if let location = asset.location {
            req.setValue(String(location.coordinate.latitude), forHTTPHeaderField: "X-Latitude")
            req.setValue(String(location.coordinate.longitude), forHTTPHeaderField: "X-Longitude")
        }

        // Both halves upload as independent jobs in any order; immich-proxy
        // links them when the second one arrives.
        if asset.mediaSubtypes.contains(.photoLive) {
            let type = resourceTypeString(for: resource)
            if type != "raw" {
                req.setValue(asset.localIdentifier, forHTTPHeaderField: "X-Live-Photo-Pair-Key")
                req.setValue(type == "video" ? "video" : "still", forHTTPHeaderField: "X-Live-Photo-Role")
            }
        }

        return req
    }

    // MARK: - Resource Helpers

    private func shouldUpload(_ resource: PHAssetResource) -> Bool {
        switch resource.type {
        case .photo, .fullSizePhoto, .video, .fullSizeVideo, .alternatePhoto,
             .pairedVideo, .fullSizePairedVideo:
            return true
        default:
            return false
        }
    }

    private static func isSupersededOriginal(_ resource: PHAssetResource, of asset: PHAsset) -> Bool {
        let rendition: PHAssetResourceType
        switch resource.type {
        case .photo: rendition = .fullSizePhoto
        case .video: rendition = .fullSizeVideo
        case .pairedVideo: rendition = .fullSizePairedVideo
        default: return false
        }
        return PHAssetResource.assetResources(for: asset).contains { $0.type == rendition }
    }

    private static func isLivePhotoVideo(resourceType: String, asset: PHAsset) -> Bool {
        resourceType == "video" && asset.mediaSubtypes.contains(.photoLive)
    }

    /// An edited Live Photo has both its original and rendered paired video,
    /// which share one job key; upload only the rendered one.
    private func oneLivePhotoVideo(_ pending: [PHAssetResource], asset: PHAsset) -> [PHAssetResource] {
        guard asset.mediaSubtypes.contains(.photoLive) else { return pending }
        let videos = pending.filter { resourceTypeString(for: $0) == "video" }
        guard videos.count > 1 else { return pending }
        let kept = videos.first { $0.type == .fullSizePairedVideo } ?? videos[0]
        return pending.filter { resourceTypeString(for: $0) != "video" || $0 === kept }
    }

    private func resourceTypeString(for resource: PHAssetResource) -> String {
        let uti = resource.uniformTypeIdentifier.lowercased()

        let rawIndicators = [
            "raw-image", "dng", "arw", "cr2", "cr3", "nef", "raf", "orf", "rw2",
        ]
        if rawIndicators.contains(where: uti.contains)
            || resource.type == .alternatePhoto
        {
            return "raw"
        }

        if uti.contains("video") || uti.contains("movie") || uti.contains("mp4")
            || uti.contains("quicktime") || resource.type == .video
            || resource.type == .fullSizeVideo
        {
            return "video"
        }

        if resource.type == .photo || resource.type == .fullSizePhoto {
            if uti.contains("heic") || uti.contains("heif") { return "heic" }
            if uti.contains("png") { return "png" }
            return "jpeg"
        }

        return "primary"
    }


    private func mimeType(for resource: PHAssetResource) -> String {
        // Use the system UTI registry for accurate MIME type resolution.
        // Substring matching fails for UTIs like "public.hevc" which contain no
        // recognisable keyword but map to a well-known MIME type.
        if let utType = UTType(resource.uniformTypeIdentifier),
            let mime = utType.preferredMIMEType
        {
            return mime
        }

        // Fallback for unrecognised UTIs
        let uti = resource.uniformTypeIdentifier.lowercased()
        let mapping: [(check: (String) -> Bool, mime: String)] = [
            ({ $0.contains("jpeg") || $0.contains("jpg") }, "image/jpeg"),
            ({ $0.contains("png") }, "image/png"),
            ({ $0.contains("heic") || $0.contains("heif") }, "image/heic"),
            ({ $0.contains("gif") }, "image/gif"),
            ({ $0.contains("raw") || $0.contains("dng") }, "image/dng"),
            ({ $0.contains("hevc") }, "video/mp4"),
            ({ $0.contains("mp4") }, "video/mp4"),
            (
                { $0.contains("quicktime") || $0.contains("mov") },
                "video/quicktime"
            ),
            ({ $0.contains("video") }, "video/mp4"),
            ({ $0.contains("image") }, "image/jpeg"),
        ]

        return mapping.first { $0.check(uti) }?.mime
            ?? "application/octet-stream"
    }

    // In-flight jobs that any YAIIU build created carry their identity in the
    // destination request's X-Device-Asset-Id header. Resolving identity from the
    // header avoids PHAssetResource.assetResource(forUploadJob:), which on iOS 27
    // faults the job's CoreData row and aborts the process (uncatchable ObjC
    // exception) for legacy jobs whose asset row no longer resolves.
    private struct JobIdentity {
        let assetLocalIdentifier: String
        let resourceType: String
        let filename: String
    }

    private func identity(for job: PHAssetResourceUploadJob) -> JobIdentity? {
        // Jobs from builds before the encoding header carry the plain filename.
        let filenameIsEncoded = job.destination.value(
            forHTTPHeaderField: UploadFilenameHeader.encodingField
        ) == UploadFilenameHeader.encoding
        if let value = job.destination.value(forHTTPHeaderField: "X-Device-Asset-Id"),
           let identity = Self.parseDeviceAssetId(value, filenameIsEncoded: filenameIsEncoded) {
            return identity
        }
        if #unavailable(iOS 27.0) {
            let resource = job.resource
            return JobIdentity(
                assetLocalIdentifier: resource.assetLocalIdentifier,
                resourceType: resourceTypeString(for: resource),
                filename: resource.originalFilename
            )
        }
        return nil
    }

    private static let resourceTypeTokens = ["primary", "raw", "video", "heic", "png", "jpeg"]

    private static func parseDeviceAssetId(_ value: String, filenameIsEncoded: Bool) -> JobIdentity? {
        // Format: "<assetLocalIdentifier>-<resourceType>-<filename>". PhotoKit local
        // identifiers are opaque, so candidate splits are not format-validated; each
        // prefix is checked against the photo library, and only the header's real
        // separator resolves to a live asset.
        var candidates: [(offset: String.Index, identity: JobIdentity)] = []
        for token in resourceTypeTokens {
            let separator = "-\(token)-"
            var searchStart = value.startIndex
            while let range = value.range(of: separator, range: searchStart..<value.endIndex) {
                let assetId = String(value[value.startIndex..<range.lowerBound])
                let filename = String(value[range.upperBound...])
                if !assetId.isEmpty, !filename.isEmpty {
                    candidates.append((
                        range.lowerBound,
                        JobIdentity(
                            assetLocalIdentifier: assetId,
                            resourceType: token,
                            filename: filenameIsEncoded ? UploadFilenameHeader.decode(filename) : filename
                        )
                    ))
                }
                searchStart = range.upperBound
            }
        }
        for candidate in candidates.sorted(by: { $0.offset < $1.offset }) {
            if Self.assetExists(identifier: candidate.identity.assetLocalIdentifier) {
                return candidate.identity
            }
        }
        return nil
    }

    private static let assetExistenceCache = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    private static func assetExists(identifier: String) -> Bool {
        // Cache hits only: an asset can be transiently absent during iCloud
        // restoration or library sync, and a cached miss would strand the job as
        // unresolvable for the rest of the process.
        if assetExistenceCache.withLock({ $0.contains(identifier) }) { return true }
        let exists = PHAsset.fetchAssets(
            withLocalIdentifiers: [identifier], options: .includingAllBurstAssets()
        ).count > 0
        if exists {
            assetExistenceCache.withLock { _ = $0.insert(identifier) }
        }
        return exists
    }

    private func currentAssetIfJobMatches(
        _ job: PHAssetResourceUploadJob,
        identity: JobIdentity
    ) -> PHAsset? {
        guard jobTargetsCurrentDestination(job),
              let asset = fetchAsset(identifier: identity.assetLocalIdentifier) else {
            return nil
        }

        // Reject unversioned legacy jobs conservatively: their existing
        // second-granularity ISO8601 header cannot distinguish nearby edits.
        // New jobs carry the precise Date bit-pattern separately.
        guard PhotoAssetVersionPolicy.matchesUploadVersion(
            job.destination.value(forHTTPHeaderField: "X-YAIIU-Asset-Version"),
            currentDate: asset.modificationDate
        ) else {
            return nil
        }

        if let value = job.destination.value(forHTTPHeaderField: "X-Is-Favorite"),
           value != (asset.isFavorite ? "true" : "false") {
            return nil
        }

        if let latitude = job.destination.value(forHTTPHeaderField: "X-Latitude"),
           let longitude = job.destination.value(forHTTPHeaderField: "X-Longitude") {
            guard let oldLat = Double(latitude),
                  let oldLong = Double(longitude),
                  let location = asset.location,
                  abs(oldLat - location.coordinate.latitude) < 0.0000001,
                  abs(oldLong - location.coordinate.longitude) < 0.0000001 else {
                return nil
            }
        } else if asset.location != nil {
            // The current asset gained location metadata after this job was created.
            return nil
        }

        return asset
    }

    private func uploadJobCapacity() -> Int {
        guard #available(iOS 26.5, *) else { return Int.max }
        let inflight = PHAssetResourceUploadJob.fetchJobs(action: .process, options: nil).count
            + PHAssetResourceUploadJob.fetchJobs(action: .acknowledge, options: nil).count
        let headroom = Swift.max(0, PHAssetResourceUploadJob.jobLimit - inflight)
        logDebug("Upload job capacity: \(headroom) available, \(inflight) unacknowledged, limit \(PHAssetResourceUploadJob.jobLimit)")
        return headroom
    }

    private let staleJobAgeLimit: TimeInterval = 24 * 60 * 60

    private func jobErrorDescription(_ job: PHAssetResourceUploadJob) -> String {
        guard #available(iOS 26.4, *), let error = job.error else {
            return "unknown error"
        }
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code): \(nsError.localizedDescription)"
    }


    private func captureTimezones(for resources: [PHAssetResource]) -> [String: TimeZone] {
        let fallback = TimeZone.current
        let identifiers = Array(Set(resources.map(\.assetLocalIdentifier)))
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: .includingAllBurstAssets())
        let group = DispatchGroup()
        let lock = NSLock()
        var resolved = Dictionary(uniqueKeysWithValues: identifiers.map { ($0, fallback) })
        var requests = [MKReverseGeocodingRequest]()

        assets.enumerateObjects { asset, _, _ in
            guard let location = asset.location,
                  let request = MKReverseGeocodingRequest(location: location) else {
                return
            }
            requests.append(request)
            group.enter()
            request.getMapItems { mapItems, _ in
                if let timezone = mapItems?.first?.timeZone {
                    lock.lock()
                    resolved[asset.localIdentifier] = timezone
                    lock.unlock()
                }
                group.leave()
            }
        }

        if group.wait(timeout: .now() + 3) == .timedOut {
            for request in requests {
                request.cancel()
            }
        }
        lock.lock()
        let snapshot = resolved
        lock.unlock()
        return snapshot
    }

    private func fetchAsset(for resource: PHAssetResource) -> PHAsset? {
        fetchAsset(identifier: resource.assetLocalIdentifier)
    }

    private func fetchAsset(identifier: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: .includingAllBurstAssets()).firstObject
    }
    
    // MARK: - iCloud Identifier
    
    private func getCloudIdentifier(for asset: PHAsset) -> String? {
        guard #available(iOS 16, *) else {
            return nil
        }
        
        let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: [asset.localIdentifier])
        
        guard let result = mappings[asset.localIdentifier] else {
            return nil
        }
        
        switch result {
        case .success(let cloudIdentifier):
            let cloudId = cloudIdentifier.stringValue
            // Skip invalid cloud IDs (format: "GUID:ID:" without hash suffix)
            if cloudId.hasSuffix(":") {
                logDebug("Invalid cloud ID format for asset \(asset.localIdentifier)")
                return nil
            }
            return cloudId
        case .failure(let error):
            logDebug("Failed to get cloud ID for asset \(asset.localIdentifier): \(error.localizedDescription)")
            return nil
        }
    }
    
    // MARK: - Logging
    
    private static let logCategory = LogCategory.backgroundUpload.rawValue
    
    private lazy var logFileWriter: LogFileWriter? = {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID
        ) else {
            return nil
        }
        let logURL = container.appendingPathComponent("background_upload.log")
        return LogFileWriter(
            fileURL: logURL,
            queueLabel: "com.fawenyo.yaiiu.bgupload.log"
        )
    }()
    
    private func log(_ message: String, level: LogLevel = .info) {
        guard level >= settings.logLevel else { return }
        let formatted = LogFormatter.formatLogEntry(
            timestamp: Date(),
            level: level,
            category: Self.logCategory,
            message: message
        )
        print(formatted)
        // Synchronous write: the system kills this process without warning, and an
        // async queue would drop the very lines that record how far a run got.
        logFileWriter?.appendSync(timestamp: Date(), level: level, category: Self.logCategory, message: message)
    }
    
    private func logDebug(_ message: String) {
        log(message, level: .debug)
    }
    
    private func logWarning(_ message: String) {
        log(message, level: .warning)
    }
    
    private func logError(_ message: String) {
        log(message, level: .error)
    }
}
@available(iOS 27.0, *)
extension BackgroundUploadExtensionCore {
    func processJobs() async -> PHBackgroundResourceUploadProcessingResult {
        resetCancellation()
        log("Processing background upload jobs...")
        guard !isCancelled else { return .processing }

        do {
            switch try processUploadJobs() {
            case .completed:
                return .completed
            case .deferred, .remaining, .scheduled:
                return .processing
            }
        } catch let error as NSError
            where error.domain == PHPhotosErrorDomain
            && error.code == PHPhotosError.limitExceeded.rawValue
        {
            logWarning("PhotoKit in-flight job limit exceeded; deferring new work")
            return .processing
        } catch {
            logError("Error: \(diagnosticError(error))")
            return .failure
        }
    }
}

@available(iOS 27.0, *)
final class BackgroundUploadExtension: PHBackgroundResourceUploadJobExtension {
    private let core = BackgroundUploadExtensionCore()

    required init() {}

    func processJobs() async -> PHBackgroundResourceUploadProcessingResult {
        await core.processJobs()
    }

    func willTerminate() async {
        core.notifyTermination()
    }
}

@available(iOS, introduced: 26.1, obsoleted: 27.0)
final class LegacyBackgroundUploadExtension: PHBackgroundResourceUploadExtension {
    private let core = BackgroundUploadExtensionCore()

    required init() {}

    func process() -> PHBackgroundResourceUploadProcessingResult {
        core.process()
    }

    func notifyTermination() {
        core.notifyTermination()
    }
}

private enum ImageTimezoneOffsetFormatter {
    static func string(for secondsFromGMT: Int) -> String {
        let sign = secondsFromGMT < 0 ? "-" : "+"
        let absoluteSeconds = abs(secondsFromGMT)
        return String(format: "%@%02d:%02d", sign, absoluteSeconds / 3600, (absoluteSeconds % 3600) / 60)
    }
}
