import Foundation
import Photos
import UIKit

/// An Apple Photos album that can be chosen as a local gallery filter.
struct PhotoAlbumOption: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
}

struct PhotoAssetResourceSnapshot: Sendable, Equatable {
    let typeDescription: String
    let uniformTypeIdentifier: String
    let originalFilename: String
    let fileSize: Int64?
}

struct PhotoAssetSnapshot: Sendable {
    let localIdentifier: String
    let modificationDate: Date?
    let isHidden: Bool
    let isBurstFrame: Bool
    let creationDate: Date?
    let isFavorite: Bool
    let hasAdjustments: Bool
    let adjustmentFormatIdentifier: String?
    let mediaType: Int
    let mediaSubtypes: UInt64
    let adjustmentVersion: String?
    let resources: [PhotoAssetResourceSnapshot]

    init(
        localIdentifier: String,
        modificationDate: Date?,
        isHidden: Bool = false,
        isBurstFrame: Bool = false,
        creationDate: Date? = nil,
        isFavorite: Bool = false,
        hasAdjustments: Bool = false,
        adjustmentFormatIdentifier: String? = nil,
        mediaType: Int = 0,
        mediaSubtypes: UInt64 = 0,
        adjustmentVersion: String? = nil,
        resources: [PhotoAssetResourceSnapshot] = []
    ) {
        self.localIdentifier = localIdentifier
        self.modificationDate = modificationDate
        self.isHidden = isHidden
        self.isBurstFrame = isBurstFrame
        self.creationDate = creationDate
        self.isFavorite = isFavorite
        self.hasAdjustments = hasAdjustments
        self.adjustmentFormatIdentifier = adjustmentFormatIdentifier
        self.mediaType = mediaType
        self.mediaSubtypes = mediaSubtypes
        self.adjustmentVersion = adjustmentVersion
        self.resources = resources
    }

    /// Lean snapshot with only the fields reconciliation consumes.
    init(asset: PHAsset, includeAdjustmentVersion: Bool = false) {
        self.init(
            asset: asset,
            isHidden: asset.isHidden,
            adjustmentVersion: includeAdjustmentVersion
                ? PhotoAssetAdjustmentVersion.make(for: asset) : nil,
            includeDiagnostics: false
        )
    }

    /// Upper bound on detailed per-asset metadata log lines per replay window.
    static let diagnosticDetailLimit = 10

    /// Snapshot consumers need only identifier, hidden state and versions.
    /// Other PHAsset properties are read only when `includeDiagnostics` is true:
    /// `adjustmentFormatIdentifier` alone costs ~1.5ms per asset on device
    /// because PhotoKit loads it lazily.
    init(
        asset: PHAsset,
        isHidden: Bool,
        adjustmentVersion: String?,
        includeDiagnostics: Bool
    ) {
        guard includeDiagnostics else {
            self.init(
                localIdentifier: asset.localIdentifier,
                modificationDate: asset.modificationDate,
                isHidden: isHidden,
                isBurstFrame: asset.isNonRepresentativeBurstFrame,
                adjustmentVersion: adjustmentVersion
            )
            return
        }
        let resourceSnapshots = PHAssetResource.assetResources(for: asset).map { resource in
            PhotoAssetResourceSnapshot(
                typeDescription: String(describing: resource.type),
                uniformTypeIdentifier: resource.uniformTypeIdentifier,
                originalFilename: resource.originalFilename,
                fileSize: (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value
            )
        }
        self.init(
            localIdentifier: asset.localIdentifier,
            modificationDate: asset.modificationDate,
            isHidden: isHidden,
            isBurstFrame: asset.isNonRepresentativeBurstFrame,
            creationDate: asset.creationDate,
            isFavorite: asset.isFavorite,
            hasAdjustments: asset.hasAdjustments,
            adjustmentFormatIdentifier: asset.adjustmentFormatIdentifier,
            mediaType: asset.mediaType.rawValue,
            mediaSubtypes: UInt64(asset.mediaSubtypes.rawValue),
            adjustmentVersion: adjustmentVersion,
            resources: resourceSnapshots
        )
    }

    func diagnosticSummary(storedModificationDate: Date?) -> String {
        func timestamp(_ date: Date?) -> String {
            guard let date else { return "nil" }
            return String(format: "%.1f", date.timeIntervalSince1970)
        }

        let resourceSummary = resources.map { resource in
            let size = resource.fileSize.map(String.init) ?? "nil"
            return "\(resource.typeDescription)/\(resource.uniformTypeIdentifier)/\(resource.originalFilename)/\(size)"
        }.joined(separator: ",")
        return "Foreground PhotoKit asset metadata: asset=\(localIdentifier), storedModificationDate=\(timestamp(storedModificationDate)), currentModificationDate=\(timestamp(modificationDate)), creationDate=\(timestamp(creationDate)), favorite=\(isFavorite), hidden=\(isHidden), hasAdjustments=\(hasAdjustments), adjustmentFormatIdentifier=\(adjustmentFormatIdentifier ?? "nil"), mediaType=\(mediaType), mediaSubtypes=\(mediaSubtypes), adjustmentVersion=\(adjustmentVersion ?? "nil"), resources=[\(resourceSummary)]"
    }

    /// Do not start hashing hidden photos merely because orphan cleanup includes
    /// them in its authoritative PhotoKit snapshot.
    static func visibleIdentifiers(in snapshots: [PhotoAssetSnapshot]) -> [String] {
        snapshots.filter { !$0.isHidden }.map(\.localIdentifier)
    }
}

struct PhotoKitBaselineProgress: Equatable, Sendable {
    enum Stage: Sendable {
        /// First-run scan of every PhotoKit identifier into the local inventory.
        case inventory
        /// Comparing cached (e.g. imported) hashes against current PhotoKit versions.
        case hashVersions
    }

    let completed: Int
    let total: Int
    let stage: Stage

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(completed) / Double(total)))
    }

    var isComplete: Bool {
        completed >= total && total > 0
    }
}



/// Journal entries read by the running replay. PhotoKit does not report a total.
final class ForegroundReplayProgress: ObservableObject {
    @Published fileprivate(set) var changesRead = 0
}

extension PhotoChangeWindow {
    func journalRange(snapshots: [PhotoAssetSnapshot]) -> PhotoChangeJournalRange {
        var states: [String: PhotoAssetChangeState] = [:]
        for snapshot in snapshots {
            states[snapshot.localIdentifier] = PhotoAssetChangeState(
                localIdentifier: snapshot.localIdentifier,
                isHidden: snapshot.isHidden,
                isBurstFrame: snapshot.isBurstFrame,
                modificationDate: snapshot.modificationDate,
                adjustmentVersion: snapshot.adjustmentVersion
            )
        }
        return journalRange(states: states)
    }
}

/// Foreground startup may avoid library-wide enumeration after the initial
/// checkpoint, but Limited Photos and transient PhotoKit failures fall back to
/// the legacy snapshot (without authoritative orphan deletion).
enum ForegroundPhotoWork {
    case incremental([String])
    case fallbackSnapshot([PhotoAssetSnapshot])
    case unavailable
}

extension PhotoLibraryEnumeration {
    @discardableResult
    static func forEach<Object>(
        in result: PHFetchResult<Object>,
        shouldStop: () -> Bool = { false },
        _ body: (Object, Int) -> Void
    ) -> Bool {
        forEach(
            count: result.count, objectAt: { result.object(at: $0) },
            shouldStop: shouldStop, body
        )
    }
}

/// Manages photo library access with lazy loading for optimal memory performance.
/// Uses PHFetchResult directly instead of materializing all PHAsset objects into arrays.
final class PhotoLibraryManager: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    /// Single shared instance so authorization grants from any entry point (grid,
    /// settings toggle) propagate to every consumer.
    static let shared = PhotoLibraryManager()

    @Published var authorizationStatus: PHAuthorizationStatus = .notDetermined
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var assetCount: Int = 0
    @Published private(set) var foregroundBaselineProgress: PhotoKitBaselineProgress?
    /// Not `@Published`: only the status text observes it, so frequent updates
    /// do not re-evaluate every view that observes this manager.
    let foregroundReplayProgress = ForegroundReplayProgress()
    /// Invalidates PhotoKit-based grid filters when favorites or album membership changes.
    @Published private(set) var libraryRevision: Int = 0
    /// A live PhotoKit event makes the persisted inventory potentially stale
    /// until the foreground journal has been replayed through that event.
    @Published private(set) var inventoryChangeRevision: Int = 0
    @Published private(set) var reconciledInventoryRevision: Int = 0

    var isInventoryReconciled: Bool {
        inventoryChangeRevision == reconciledInventoryRevision
    }

    @MainActor
    func acknowledgeInventoryReconciliation(through revision: Int) {
        guard revision <= inventoryChangeRevision else { return }
        if revision > reconciledInventoryRevision {
            reconciledInventoryRevision = revision
        }
    }
    /// The grid may only interpret index-based filters against this fetch generation.
    /// Both the fetch and the identifier snapshot get the same generation.
    @Published private(set) var assetFetchGeneration: Int = 0
    /// Content-only fetch replacements preserve numeric positions. Structural
    /// changes and explicit reloads invalidate every open filtered index.
    private var indexGeneration = PhotoLibraryIndexGeneration()
    var assetIndexGeneration: Int { indexGeneration.value }
    @Published private(set) var orderedIdentifiersGeneration: Int? = nil
    /// The generation at which PhotoKit last required a nonincremental reload.
    /// A pending full reload also carries through superseding notifications.
    private(set) var fullReloadGeneration: Int = 0

    /// Local identifiers in fetch order, built on demand for indexed filters
    /// and identity reconciliation. The default grid counts with bounded queries.
    @Published private(set) var orderedLocalIdentifiers = PhotoIdentifierList()

    /// Photos the grid shows although they are only on the server, newest first.
    @Published private(set) var serverAssets: [RemoteAsset] = []
    /// The unfiltered grid.
    @Published private(set) var timeline = LibraryTimeline()
    @MainActor private var serverAssetsTask: Task<Void, Never>?
    /// State of this device's photos when `serverAssets` was last worked out; nil
    /// when that has to be done again anyway.
    @MainActor private var comparedState: [Int]?
    /// Whether the first fetch still has to bring back the list of the last launch.
    @MainActor private var restoresServerAssets = true
    private let serverAssetsSaveQueue = DispatchQueue(label: "PhotoLibraryManager.serverAssets", qos: .utility)
    
    private var identifierScanTask: Task<PhotoIdentifierList?, Never>?
    @MainActor private var identifierScanGeneration: Int?
    @MainActor private var wantsIdentifierSnapshot = false
    private var isFetchScheduled = false
    private var _fetchResult: PHFetchResult<PHAsset>?
    private let fetchResultLock = NSLock()
    private var albumFetchResult: PHFetchResult<PHAssetCollection>?

    /// Whether this instance is currently registered as a library change observer.
    /// Registration is deferred until access is granted so that constructing this
    /// manager (e.g. at app launch, before login) does not trigger the system photo
    /// permission prompt.
    private var isObservingLibrary = false
    
    /// Thread-safe access to fetch result
    var fetchResult: PHFetchResult<PHAsset>? {
        fetchResultLock.lock()
        defer { fetchResultLock.unlock() }
        return _fetchResult
    }
    
    private override init() {
        super.init()
        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if authorizationStatus == .authorized || authorizationStatus == .limited {
            fetchResultLock.lock()
            albumFetchResult = Self.fetchUserAlbums()
            fetchResultLock.unlock()
            fetchAssets()
            startObservingLibrary()
        }
    }

    deinit {
        identifierScanTask?.cancel()
        if isObservingLibrary {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
        }
    }

    /// Registers as a library change observer. Accessing PHPhotoLibrary.shared() while
    /// authorization is undetermined prompts the user, so this is only called once
    /// access has been granted.
    private func startObservingLibrary() {
        guard !isObservingLibrary else { return }
        PHPhotoLibrary.shared().register(self)
        isObservingLibrary = true
    }

    /// Incrementally applies library changes so photos captured while the app was
    /// backgrounded appear on foreground without a full re-fetch.
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        // Album membership and favorite changes can leave the all-assets count unchanged.
        // Notify filters even if PhotoKit supplies no changes for the all-assets fetch.
        DispatchQueue.main.async { [weak self] in
            self?.libraryRevision &+= 1
        }
        fetchResultLock.lock()
        let albums = albumFetchResult
        fetchResultLock.unlock()

        if let albums,
           let albumChanges = changeInstance.changeDetails(for: albums) {
            fetchResultLock.lock()
            albumFetchResult = albumChanges.fetchResultAfterChanges
            fetchResultLock.unlock()
            Task { await AlbumSyncService.shared.syncIfEnabled() }
        }

        guard let currentResult = fetchResult,
              let changes = changeInstance.changeDetails(for: currentResult) else {
            return
        }

        let hasIncrementalChanges = changes.hasIncrementalChanges
        let insertedCount = changes.insertedIndexes?.count ?? 0
        let removedCount = changes.removedIndexes?.count ?? 0
        let hasMoves = changes.hasMoves

        // Most edits provide changedIndexes; avoid eagerly materializing
        // changedObjects on that path. Some in-place edits provide only
        // changedObjects, however, and must still invalidate their thumbnails.
        let changedIndexes = changes.changedIndexes
        var fallbackChangedIdentifiers: Set<String> = []
        var fallbackChangedVersions: [String: String] = [:]
        if hasIncrementalChanges && (changedIndexes?.isEmpty ?? true) {
            autoreleasepool {
                let changedObjects = changes.changedObjects
                let inspectVersions = PhotoKitInventoryChangePolicy.shouldInspectVersions(
                    isIncremental: hasIncrementalChanges, insertedCount: insertedCount,
                    removedCount: removedCount, hasMoves: hasMoves, changedCount: changedObjects.count
                )
                for asset in changedObjects {
                    fallbackChangedIdentifiers.insert(asset.localIdentifier)
                    if inspectVersions {
                        fallbackChangedVersions[asset.localIdentifier] = PhotoAssetAdjustmentVersion.make(for: asset)
                    }
                }
            }
        }

        // Skip only truly empty incremental notifications. A changedObjects-only
        // update must be published even when changedIndexes is empty.
        if hasIncrementalChanges {
            let insertedEmpty = changes.insertedIndexes?.isEmpty ?? true
            let removedEmpty = changes.removedIndexes?.isEmpty ?? true
            let changedEmpty = changedIndexes?.isEmpty ?? true
            if insertedEmpty && removedEmpty && changedEmpty &&
               !hasMoves && fallbackChangedIdentifiers.isEmpty {
                return
            }
        }

        let updatedResult = changes.fetchResultAfterChanges
        let count = updatedResult.count

        // changedIndexes uses after-state positions, including in-place edits.
        // Prefer a pooled indexed lookup; fallback identifiers were gathered
        // above only when PhotoKit did not provide any changed positions.
        // Only assets whose image content changed need new thumbnails or a
        // version check: iCloud thumbnail downloads triggered by scrolling arrive
        // as metadata-only updates and would otherwise start a replay each time.
        var contentChangedIdentifiers = fallbackChangedIdentifiers
        var changedVersions = fallbackChangedVersions
        let isStructurallyStable = hasIncrementalChanges && insertedCount == 0 && removedCount == 0 && !hasMoves
        if hasIncrementalChanges, let changedIndexes, !changedIndexes.isEmpty {
            let inspectVersions = PhotoKitInventoryChangePolicy.shouldInspectVersions(
                isIncremental: hasIncrementalChanges, insertedCount: insertedCount,
                removedCount: removedCount, hasMoves: hasMoves, changedCount: changedIndexes.count
            )
            PhotoLibraryEnumeration.forEach(
                indices: changedIndexes, objectAt: { updatedResult.object(at: $0) }
            ) { asset, index in
                // Without structural changes, before- and after-state positions match.
                let contentChanged = !isStructurallyStable ||
                    changeInstance.changeDetails(for: currentResult.object(at: index))?.assetContentChanged != false
                guard contentChanged else { return }
                contentChangedIdentifiers.insert(asset.localIdentifier)
                if inspectVersions {
                    changedVersions[asset.localIdentifier] = PhotoAssetAdjustmentVersion.make(for: asset)
                }
            }
        }
        let identifiersToInvalidate = contentChangedIdentifiers
        let requiresInventoryReconciliation: Bool
        if isStructurallyStable && contentChangedIdentifiers.isEmpty {
            // Adjustment versions change only with content, and hidden assets
            // leave this fetch structurally, so nothing persisted can be stale.
            requiresInventoryReconciliation = false
        } else if !changedVersions.isEmpty,
           let storedVersions = Self.storedAdjustmentVersions(for: Array(changedVersions.keys)) {
            requiresInventoryReconciliation = PhotoKitInventoryChangePolicy.requiresReconciliation(
                isIncremental: hasIncrementalChanges, insertedCount: insertedCount,
                removedCount: removedCount, hasMoves: hasMoves,
                currentVersions: changedVersions, storedVersions: storedVersions
            )
        } else {
            requiresInventoryReconciliation = true
        }
        if !requiresInventoryReconciliation {
            logDebug(
                "PhotoKit metadata-only update skipped inventory reconciliation: " +
                "changed=\(changedIndexes?.count ?? 0), contentChanged=\(contentChangedIdentifiers.count)",
                category: .hash
            )
        }

        // Content-only replacements retain the identifier order. Reuse a ready
        // snapshot; structural changes and unfinished snapshots need a scan.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // For nonincremental changes PhotoKit cannot identify which assets
            // changed, so all cached previews and RAW metadata must be refreshed.
            // Incremental edits keep their lightweight per-asset invalidation.
            if !hasIncrementalChanges {
                ThumbnailCache.shared.invalidateAllThumbnails()
                RAWFormatChecker.shared.clearCache()
            } else {
                for identifier in identifiersToInvalidate {
                    ThumbnailCache.shared.invalidateThumbnail(for: identifier)
                    RAWFormatChecker.shared.invalidateCachedStatus(for: identifier)
                }
            }
            // If a second PhotoKit notification supersedes an unfinished
            // nonincremental scan, the surviving generation still needs the
            // full thumbnail/metadata refresh.
            let awaitingFullReload = self.fullReloadGeneration > 0 &&
                self.fullReloadGeneration == self.assetFetchGeneration &&
                self.orderedIdentifiersGeneration != self.assetFetchGeneration
            let previousIndexGeneration = self.assetIndexGeneration
            let snapshotIsReady = self.orderedIdentifiersGeneration == self.assetFetchGeneration
            // Publish invalidation before changing the grid fetch generation.
            // Consumers must not display SQLite badge data from the old cursor.
            // Metadata-only updates leave that data valid.
            if requiresInventoryReconciliation {
                self.inventoryChangeRevision &+= 1
            }
            self.indexGeneration.recordChange(
                isIncremental: hasIncrementalChanges,
                insertedCount: insertedCount, removedCount: removedCount, hasMoves: hasMoves
            )
            let canReuseIdentifiers = self.indexGeneration.canReuseIdentifiers(
                from: previousIndexGeneration, snapshotIsReady: snapshotIsReady,
                snapshotCount: self.orderedLocalIdentifiers.count, assetCount: count
            )
            self.assetFetchGeneration &+= 1
            let generation = self.assetFetchGeneration
            if !hasIncrementalChanges || awaitingFullReload {
                self.fullReloadGeneration = generation
            }
            if !canReuseIdentifiers {
                self.orderedIdentifiersGeneration = nil
                self.orderedLocalIdentifiers = PhotoIdentifierList()
            }
            self.fetchResultLock.lock()
            self._fetchResult = updatedResult
            self.fetchResultLock.unlock()
            self.assetCount = count
            self.updateTimeline()

            if canReuseIdentifiers {
                self.orderedIdentifiersGeneration = generation
                self.libraryRevision &+= 1
                return
            }

            if self.wantsIdentifierSnapshot {
                self.requestIdentifierSnapshot()
            }
            self.libraryRevision &+= 1
        }
    }

    private static let adjustmentVersionLookupQueue = DispatchQueue(
        label: "PhotoLibraryManager.adjustmentVersionLookup", qos: .utility
    )
    private static let adjustmentVersionLookupLock = NSLock()
    private static var adjustmentVersionLookupInFlight = false

    /// Returns nil when the database is busy (e.g. a long baseline transaction)
    /// so PhotoKit notifications are never held behind it; callers then
    /// reconcile as if the versions had changed. At most one lookup waits on
    /// the database at a time.
    private static func storedAdjustmentVersions(for identifiers: [String]) -> [String: String]? {
        adjustmentVersionLookupLock.lock()
        guard !adjustmentVersionLookupInFlight else {
            adjustmentVersionLookupLock.unlock()
            return nil
        }
        adjustmentVersionLookupInFlight = true
        adjustmentVersionLookupLock.unlock()

        return BoundedQueueLookup.run(on: adjustmentVersionLookupQueue, timeout: .milliseconds(50)) {
            let versions = DatabaseManager.shared.storedAdjustmentVersions(for: identifiers)
            adjustmentVersionLookupLock.lock()
            adjustmentVersionLookupInFlight = false
            adjustmentVersionLookupLock.unlock()
            return versions
        }
    }

    /// Enumerate user-accessible albums without retaining PhotoKit collection objects in SwiftUI.
    static func availableAlbums() -> [PhotoAlbumOption] {
        let collections = PHAssetCollection.fetchAssetCollections(
            with: .album, subtype: .any, options: nil
        )
        var albums: [PhotoAlbumOption] = []
        albums.reserveCapacity(collections.count)
        PhotoLibraryEnumeration.forEach(in: collections) { collection, _ in
            albums.append(PhotoAlbumOption(
                id: collection.localIdentifier,
                title: collection.localizedTitle ?? ""
            ))
        }
        return albums.sorted {
            let comparison = $0.title.localizedStandardCompare($1.title)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
    }

    /// Use PhotoKit's native Favorites smart album, then map identifiers to the
    /// already-ordered main-library index. No PHAsset array is retained.
    static func favoriteIndices(in orderedIdentifiers: PhotoIdentifierList) -> [Int] {
        let favorites = PHAssetCollection.fetchAssetCollections(
            with: .smartAlbum, subtype: .smartAlbumFavorites, options: nil
        )
        guard let collection = favorites.firstObject else { return [] }
        return indices(in: orderedIdentifiers, collection: collection)
    }

    static func albumIndices(in orderedIdentifiers: PhotoIdentifierList, albumID: String) -> [Int] {
        let collections = PHAssetCollection.fetchAssetCollections(
            withLocalIdentifiers: [albumID], options: nil
        )
        guard let collection = collections.firstObject,
              collection.assetCollectionType == .album else { return [] }
        return indices(in: orderedIdentifiers, collection: collection)
    }

    private static func indices(in orderedIdentifiers: PhotoIdentifierList, collection: PHAssetCollection) -> [Int] {
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        let assets = PHAsset.fetchAssets(in: collection, options: options)
        var members = Set<String>(minimumCapacity: assets.count)
        PhotoLibraryEnumeration.forEach(in: assets, shouldStop: { Task.isCancelled }) { asset, _ in
            members.insert(asset.localIdentifier)
        }
        guard !Task.isCancelled else { return [] }
        return matchingIndices(in: orderedIdentifiers, members: members)
    }

    /// Pure indexing helper: preserves the main grid's newest-first order and
    /// excludes limited-library-inaccessible/hidden assets.
    static func matchingIndices(in orderedIdentifiers: some Collection<String>, members: Set<String>) -> [Int] {
        var indices: [Int] = []
        indices.reserveCapacity(min(orderedIdentifiers.count, members.count))
        for (index, id) in orderedIdentifiers.enumerated() where members.contains(id) {
            indices.append(index)
        }
        return indices
    }

    private static func fetchUserAlbums() -> PHFetchResult<PHAssetCollection> {
        PHAssetCollection.fetchAssetCollections(
            with: .album,
            subtype: .albumRegular,
            options: nil
        )
    }
    
    /// Settings may change Photos permission while this singleton is alive.
    /// Invalidate the inventory badge before reloading the visible fetch.
    @MainActor
    func refreshAuthorizationStatus() {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard current != authorizationStatus else { return }
        authorizationStatus = current
        inventoryChangeRevision &+= 1
        if current == .authorized || current == .limited {
            // A Settings grant can occur after initialization while Photos
            // access was denied. Mirror requestAuthorization's setup: the
            // initial fetch alone does not subscribe to future PHChange events.
            fetchResultLock.lock()
            albumFetchResult = Self.fetchUserAlbums()
            fetchResultLock.unlock()
            startObservingLibrary()
            fetchAssets()
        }
    }

    func requestAuthorization(completion: ((PHAuthorizationStatus) -> Void)? = nil) {
        let currentStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if currentStatus == .authorized || currentStatus == .limited {
            DispatchQueue.main.async {
                self.authorizationStatus = currentStatus
                self.fetchResultLock.lock()
                let shouldFetchAssets = self._fetchResult == nil
                self.albumFetchResult = Self.fetchUserAlbums()
                self.fetchResultLock.unlock()
                if shouldFetchAssets {
                    self.fetchAssets()
                }
                self.startObservingLibrary()
                completion?(currentStatus)
            }
            return
        }

        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                self.authorizationStatus = status
                if status == .authorized || status == .limited {
                    self.fetchResultLock.lock()
                    self.albumFetchResult = Self.fetchUserAlbums()
                    self.fetchResultLock.unlock()
                    self.fetchAssets()
                    self.startObservingLibrary()
                }
                completion?(status)
            }
        }
    }
    
    /// Fetches assets lazily - only creates PHFetchResult without materializing PHAsset objects.
    /// PHFetchResult is a lazy collection that loads assets on-demand.
    func fetchAssets() {
        fetchResultLock.lock()
        guard !isFetchScheduled else {
            fetchResultLock.unlock()
            return
        }
        isFetchScheduled = true
        fetchResultLock.unlock()
        Task {
            defer { finishScheduledFetch() }
            await fetchAssetsAsync()
        }
    }

    private func finishScheduledFetch() {
        fetchResultLock.lock()
        isFetchScheduled = false
        fetchResultLock.unlock()
    }
    
    /// Async version of fetchAssets for proper await support in pull-to-refresh.
    @MainActor
    func fetchAssetsAsync() async {
        isLoading = true

        // Fetch the lazy PHFetchResult first. `count` is O(1), so the grid can paint
        // immediately via lazy `asset(at:)` access. Enumerating every identifier for a
        // large library takes several seconds and must not block the first paint.
        let restores = restoresServerAssets
        async let savedServerAssets = restores ? Self.savedServerAssets() : []
        let result = await Task.detached(priority: .userInitiated) {
            PHAsset.fetchAssets(with: Self.libraryFetchOptions())
        }.value

        let lastShown = await savedServerAssets
        // A logout meanwhile means they must not be shown.
        if restores && restoresServerAssets {
            restoresServerAssets = false
            serverAssets = lastShown
        }

        indexGeneration.recordReload()
        assetFetchGeneration &+= 1
        orderedIdentifiersGeneration = nil
        orderedLocalIdentifiers = PhotoIdentifierList()
        fetchResultLock.lock()
        _fetchResult = result
        fetchResultLock.unlock()

        assetCount = result.count
        updateTimeline()
        isLoading = false

        // The default grid needs only the lazy fetch. Build full positions only
        // after an indexed filter or detail reconciliation requests them.
        if wantsIdentifierSnapshot {
            requestIdentifierSnapshot()
        }
        libraryRevision &+= 1

        await triggerFavoriteSync()
        await AlbumSyncService.shared.syncIfEnabled()
    }
    
    // MARK: - Photos Only on the Server

    @MainActor
    private func updateTimeline() {
        guard let fetchResult else { return }
        timeline = LibraryTimeline(photos: fetchResult, serverAssets: serverAssets)
    }

    @MainActor
    private func setServerAssets(_ assets: [RemoteAsset]) {
        // Even when the grid stays the same: a sync that starts over drops the saved list.
        serverAssetsSaveQueue.async { DatabaseManager.shared.saveServerOnlyAssets(assets) }
        guard assets != serverAssets else { return }
        logDebug("Photos only on the server: \(assets.count)", category: .app)
        serverAssets = assets
        updateTimeline()
    }

    /// The list the grid showed last, so that a launch does not wait for the
    /// server or a library scan to show it again.
    nonisolated private static func savedServerAssets() async -> [RemoteAsset] {
        guard UserDefaults.standard.bool(forKey: SettingsManager.isLoggedInKey) else { return [] }
        let login = SharedSettings.shared.initialServerMatch.requiredSince
        // The photos of this device must not wait for a database that is still migrating.
        return BoundedQueueLookup.run(on: .global(qos: .userInitiated), timeout: .seconds(1)) {
            DatabaseManager.shared.savedServerOnlyAssets(syncedSince: login)
        } ?? []
    }

    /// The photos of an account must not outlive its login.
    @MainActor
    func removeServerAssets() {
        serverAssetsTask?.cancel()
        comparedState = nil
        restoresServerAssets = false
        setServerAssets([])
    }

    /// Call whenever the server's list or the photos of this device may have
    /// changed. Calls in quick succession are merged, and a call does nothing when
    /// everything is as it was the last time.
    @MainActor
    func refreshServerAssets(serverChanged: Bool = false) {
        // A sync can finish after a logout, while the cache still holds that account.
        guard UserDefaults.standard.bool(forKey: SettingsManager.isLoggedInKey) else { return }
        if serverChanged { comparedState = nil }
        let state = [HashManager.shared.countAffectingStatusGeneration, assetIndexGeneration]
        guard comparedState != state else { return }
        serverAssetsTask?.cancel()
        serverAssetsTask = Task { [self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let assets = await Task.detached(priority: .utility) { Self.serverOnlyAssets() }.value
            guard !Task.isCancelled, let assets else { return }
            comparedState = state
            setServerAssets(assets)
        }
    }

    /// Nil while it cannot be told which photos are only on the server.
    nonisolated private static func serverOnlyAssets() -> [RemoteAsset]? {
        let login = SharedSettings.shared.initialServerMatch.requiredSince
        guard var assets = DatabaseManager.shared.serverOnlyAssets(syncedSince: login) else { return nil }
        guard !assets.isEmpty else { return [] }
        guard let unmatched = unmatchedCaptureSeconds() else { return nil }
        assets.removeAll { unmatched.contains(captureSecond($0.creationDate)) }
        return assets
    }

    /// When the photos of this device were taken that are not known to be on the
    /// server. A server photo of the same second can be a copy or an older version.
    nonisolated private static func unmatchedCaptureSeconds() -> Set<Int>? {
        var seconds = Set<Int>()
        func add(_ photos: PHFetchResult<PHAsset>) {
            PhotoLibraryEnumeration.forEach(in: photos) { asset, _ in
                if let date = asset.creationDate { seconds.insert(captureSecond(date)) }
            }
        }

        // A photo hidden on this device must not come back through its server copy.
        // iOS reports hidden photos only while the Hidden album is unlocked in
        // Settings; otherwise only those with a cached hash can be recognized.
        let hidden = PHFetchOptions()
        hidden.includeHiddenAssets = true
        hidden.predicate = NSPredicate(format: "isHidden == YES")
        add(PHAsset.fetchAssets(with: hidden))

        if let identifiers = DatabaseManager.shared.notUploadedVisibleAssets() {
            // In parts, because a PHFetchResult keeps every asset it has served.
            for start in stride(from: 0, to: identifiers.count, by: 1_000) {
                let part = Array(identifiers[start..<min(start + 1_000, identifiers.count)])
                autoreleasepool { add(PHAsset.fetchAssets(withLocalIdentifiers: part, options: nil)) }
            }
        } else if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited {
            // There is no inventory for Limited Photos, so it can be any of them.
            add(PHAsset.fetchAssets(with: libraryFetchOptions()))
        } else {
            return nil
        }
        return seconds
    }

    nonisolated private static func captureSecond(_ date: Date) -> Int {
        Int(date.timeIntervalSince1970.rounded(.down))
    }

    /// Detail can use its original valid positions immediately. Later library
    /// changes must build an identity snapshot before reconciling moved assets.
    @MainActor
    func requireIdentifierSnapshotsForChanges() {
        wantsIdentifierSnapshot = true
    }

    @MainActor
    func requestIdentifierSnapshot() {
        wantsIdentifierSnapshot = true
        guard !isLoading, let result = fetchResult,
              orderedIdentifiersGeneration != assetFetchGeneration,
              identifierScanGeneration != assetFetchGeneration else { return }
        let generation = assetFetchGeneration
        identifierScanGeneration = generation
        let scanTask = startIdentifierScan(for: result)
        Task { [weak self] in
            let identifiers = await scanTask.value
            guard let self, self.assetFetchGeneration == generation,
                  self.fetchResult === result else { return }
            self.identifierScanGeneration = nil
            guard let identifiers else { return }
            self.orderedLocalIdentifiers = identifiers
            self.orderedIdentifiersGeneration = generation
            self.libraryRevision &+= 1
        }
    }

    /// The grid's library fetch. Identifier scans use the same options so their
    /// positions match the displayed fetch result.
    nonisolated private static func libraryFetchOptions() -> PHFetchOptions {
        let fetchOptions = PHFetchOptions()
        fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        fetchOptions.includeHiddenAssets = false
        return fetchOptions
    }

    /// The photos of the grid for reading many of them. A PHFetchResult keeps about
    /// 300 KB for every 200 photos it has served until it is released (~150 MB for a
    /// 100k library), and the grid's own one stays until the library changes.
    nonisolated static func temporaryLibraryFetch() -> PHFetchResult<PHAsset> {
        let options = libraryFetchOptions()
        options.wantsIncrementalChangeDetails = false
        return PHAsset.fetchAssets(with: options)
    }

    @MainActor
    private func startIdentifierScan(for result: PHFetchResult<PHAsset>) -> Task<PhotoIdentifierList?, Never> {
        identifierScanTask?.cancel()
        let expectedCount = result.count
        let task = Task.detached(priority: .utility) { () -> PhotoIdentifierList? in
            // Read fixed windows, each from a fresh fetch released right after, so at
            // most one window's batches are alive at once.
            let chunkSize = 10_000
            var identifiers = PhotoIdentifierList()
            identifiers.reserveCapacity(expectedCount)
            var start = 0
            while start < expectedCount {
                if Task.isCancelled { return nil }
                let end = min(start + chunkSize, expectedCount)
                let completed: Bool = autoreleasepool {
                    let scanResult = Self.temporaryLibraryFetch()
                    // A change not yet delivered to the grid would misalign positions:
                    // require the same count and the same assets at the window edges.
                    guard scanResult.count == expectedCount,
                          scanResult.object(at: start).localIdentifier == result.object(at: start).localIdentifier,
                          scanResult.object(at: end - 1).localIdentifier == result.object(at: end - 1).localIdentifier
                    else { return false }
                    return PhotoLibraryEnumeration.forEach(
                        indices: start..<end,
                        objectAt: { scanResult.object(at: $0) },
                        shouldStop: { Task.isCancelled }
                    ) { asset, _ in
                        identifiers.append(asset.localIdentifier)
                    }
                }
                guard completed else { return nil }
                start += chunkSize
            }
            return identifiers
        }
        identifierScanTask = task
        return task
    }

    /// Returns the formatted date for a given asset index.
    func creationDate(at index: Int) -> Date? {
        guard let asset = asset(at: index) else { return nil }
        return asset.creationDate
    }
    
    /// Returns asset at specific index. This is the preferred way to access assets
    /// as it only materializes one PHAsset object at a time.
    func asset(at index: Int) -> PHAsset? {
        guard let result = fetchResult, index >= 0, index < result.count else {
            return nil
        }
        return result.object(at: index)
    }
    
    /// Bound temporary PhotoKit allocations when only the identifier is needed.
    func localIdentifier(at index: Int) -> String? {
        return autoreleasepool { asset(at: index)?.localIdentifier }
    }
    
    /// Returns assets within index range for batch operations.
    /// Use sparingly - prefer index-based access for UI rendering.
    func assets(in range: Range<Int>) -> [PHAsset] {
        guard let result = fetchResult else { return [] }
        let clampedRange = max(0, range.lowerBound)..<min(result.count, range.upperBound)
        guard clampedRange.lowerBound < clampedRange.upperBound else { return [] }
        
        let indexSet = IndexSet(clampedRange)
        return result.objects(at: indexSet)
    }
    
    /// Returns all identifiers with bounded temporary PhotoKit allocations.
    func allLocalIdentifiers() -> [String] {
        guard let result = fetchResult else { return [] }
        var identifiers: [String] = []
        identifiers.reserveCapacity(result.count)

        PhotoLibraryEnumeration.forEach(in: result) { asset, _ in
            identifiers.append(asset.localIdentifier)
        }
        return identifiers
    }

    /// The grid intentionally excludes hidden Photos, but orphan cleanup must
    /// compare with a hidden-inclusive snapshot or it could delete valid hashes.
    func allAssetSnapshots(includingHidden: Bool = false) -> [PhotoAssetSnapshot] {
        let result: PHFetchResult<PHAsset>
        if includingHidden {
            let options = PHFetchOptions.includingAllBurstAssets()
            options.includeHiddenAssets = true
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            result = PHAsset.fetchAssets(with: options)
        } else {
            guard let visibleResult = fetchResult else { return [] }
            result = visibleResult
        }

        var snapshots: [PhotoAssetSnapshot] = []
        snapshots.reserveCapacity(result.count)
        PhotoLibraryEnumeration.forEach(in: result) { asset, _ in
            snapshots.append(PhotoAssetSnapshot(
                asset: asset,
                includeAdjustmentVersion: true
            ))
        }
        return snapshots
    }
    
    // MARK: - Foreground PhotoKit Delta Reconciliation

    /// Independent of the background upload extension's own change cursor.
    /// Serialized because launch, foregrounding, and initial asset loading may
    /// all request a scan at nearly the same time.
    private static let foregroundChangeQueue =
        DispatchQueue(label: "com.fawenyo.yaiiu.foreground-photo-changes")

    /// Serialized with foreground PhotoKit reconciliation so an import or
    /// startup baseline cannot race a second baseline pass.
    private var hasBackfilledUnknownHashVersions = false

    /// An import can add hashes with NULL dates (and, from older Immich
    /// databases, NULL versions) while the app is running.
    /// Replay any outstanding PhotoKit changes before binding imported hashes
    /// to dates; calling the baseline directly would hide an offline edit.
    func backfillUnknownHashVersionsAfterImport() {
        // Imports can add unverified hashes while a different task is
        // performing cloud verification. Reconcile/invalidate those hashes
        // under the same gate before a server check can trust them.
        // Keep this work off the importer's/UI's completion path.
        Task.detached(priority: .utility) { [weak self] in
            await ServerAssetVerificationGate.shared.acquire()
            guard let self else {
                await ServerAssetVerificationGate.shared.release()
                return
            }
            _ = self.prepareForegroundPhotoWork(forceVersionBaseline: true)
            await ServerAssetVerificationGate.shared.release()
        }
    }

    private func backfillUnknownHashVersionsLocked(
        force: Bool,
        excludingIdentifiers: Set<String> = []
    ) {
        guard force || !hasBackfilledUnknownHashVersions else { return }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        hasBackfilledUnknownHashVersions = true

        let db = DatabaseManager.shared
        let totalRows = db.countHashCacheRowsNeedingPhotoKitBaseline()
        guard totalRows > 0 else { return }
        publishForegroundBaselineProgress(
            PhotoKitBaselineProgress(completed: 0, total: totalRows, stage: .hashVersions)
        )
        defer {
            publishForegroundBaselineProgress(nil)
            // Recheck pending work after version metadata has been updated.
            DispatchQueue.main.async { [weak self] in
                self?.inventoryChangeRevision &+= 1
            }
        }

        let options = PHFetchOptions.includingAllBurstAssets()
        options.includeHiddenAssets = true
        options.wantsIncrementalChangeDetails = false
        let batchSize = 300
        var cursor: String?
        var completed = 0
        var matched = 0
        var filled = 0
        var invalidated = 0

        // Use keyset pagination instead of retaining every imported hash row.
        // Advance the cursor before committing each page, since successfully
        // backfilled rows disappear from the eligible SQL result set.
        while completed < totalRows {
            let page = db.hashCacheRowsNeedingPhotoKitBaseline(
                after: cursor, limit: batchSize
            )
            guard let lastIdentifier = page.last?.localIdentifier else { break }
            cursor = lastIdentifier
            completed += page.count

            let batch = page.filter {
                !excludingIdentifiers.contains($0.localIdentifier)
            }
            if batch.isEmpty {
                publishForegroundBaselineProgress(
                    PhotoKitBaselineProgress(completed: completed, total: totalRows, stage: .hashVersions)
                )
                continue
            }

            // Include the PHFetchResult itself in the pool: the per-asset pool
            // alone does not release PhotoKit's batch-level native allocations.
            let updates: [(
                localIdentifier: String,
                sha1Hash: String,
                modificationDate: Date?,
                adjustmentVersion: String
            )] = autoreleasepool {
                let checksums = Dictionary(uniqueKeysWithValues: batch.map {
                    ($0.localIdentifier, $0.sha1Hash)
                })
                let assets = PHAsset.fetchAssets(
                    withLocalIdentifiers: batch.map(\.localIdentifier),
                    options: options
                )
                var updates: [(
                    localIdentifier: String,
                    sha1Hash: String,
                    modificationDate: Date?,
                    adjustmentVersion: String
                )] = []
                updates.reserveCapacity(batch.count)
                PhotoLibraryEnumeration.forEach(in: assets) { asset, _ in
                    guard !asset.isHidden,
                          let checksum = checksums[asset.localIdentifier]
                    else { return }
                    updates.append((
                        localIdentifier: asset.localIdentifier,
                        sha1Hash: checksum,
                        modificationDate: asset.modificationDate,
                        adjustmentVersion: PhotoAssetAdjustmentVersion.make(for: asset)
                    ))
                }
                return updates
            }
            matched += updates.count
            let result = db.backfillPhotoKitVersionMetadata(updates)
            filled += result.filled
            invalidated += result.invalidated
            publishForegroundBaselineProgress(
                PhotoKitBaselineProgress(completed: completed, total: totalRows, stage: .hashVersions)
            )
        }
        logDebug(
            "PhotoKit hash-version baseline: needingMetadata=\(totalRows), foundAsset=\(matched), filled=\(filled), invalidated=\(invalidated), unresolved=\(totalRows - filled - invalidated)",
            category: .hash
        )
    }

    private func publishForegroundBaselineProgress(_ progress: PhotoKitBaselineProgress?) {
        DispatchQueue.main.async { [weak self] in
            self?.foregroundBaselineProgress = progress
        }
    }

    private func publishForegroundChangesRead(_ count: Int) {
        DispatchQueue.main.async { [foregroundReplayProgress] in
            guard foregroundReplayProgress.changesRead != count else { return }
            foregroundReplayProgress.changesRead = count
        }
    }

    /// Call on a background queue, never on the first-paint UI path.
    /// On normal launches this reads PhotoKit persistent history plus durable
    /// unresolved IDs; it does NOT walk the entire asset library.
    func prepareForegroundPhotoWork() -> ForegroundPhotoWork {
        prepareForegroundPhotoWork(forceVersionBaseline: false)
    }

    /// Both startup and post-import reconciliation use the same serialized
    /// PhotoKit journal replay before any unknown hash receives a baseline.
    private func prepareForegroundPhotoWork(forceVersionBaseline: Bool) -> ForegroundPhotoWork {
        Self.foregroundChangeQueue.sync {
            let result = prepareForegroundPhotoWorkLocked()
            publishForegroundChangesRead(0)
            // Caller holds ServerAssetVerificationGate across this method.
            // Backfill may invalidate old checksums; never let server
            // verification bind an iCloud ID using one of those stale hashes.
            // This still executes on PhotoGrid's detached utility task, not
            // on the UI thread. Each SQLite window commits independently.
            if case .incremental = result {
                backfillUnknownHashVersionsLocked(force: forceVersionBaseline)
            }
            return result
        }
    }

    /// Replays the journal from a background task and returns whether it reached
    /// the end. Committed windows survive a stop. States that need a full library
    /// scan, which cannot be interrupted, are left to the next foreground pass.
    /// Call while holding ServerAssetVerificationGate.
    func catchUpPhotoJournal(stopRequested: @escaping () -> Bool) -> Bool {
        Self.foregroundChangeQueue.sync {
            let db = DatabaseManager.shared
            guard !stopRequested(),
                  PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                  let foregroundToken = db.loadForegroundPhotoToken(),
                  db.isLocalPhotoInventoryReady() else { return false }
            if let backgroundToken = db.loadBackgroundPhotoToken(), backgroundToken != foregroundToken {
                logDebug("Background catch-up skipped: cursors need realignment in the foreground", category: .hash)
                return false
            }
            let result = prepareForegroundPhotoWorkLocked(allowRealign: false, stopRequested: stopRequested)
            publishForegroundChangesRead(0)
            if case .incremental = result { return true }
            return false
        }
    }

    /// Returns false when `isOver`, given the seconds spent, ended it before the end
    /// of the change history; true when the history was read, or when only
    /// `prepareForegroundPhotoWork` can handle it. Call while holding
    /// ServerAssetVerificationGate.
    private func readPhotoJournal(until isOver: @escaping (TimeInterval) -> Bool) -> Bool {
        let startedAt = Date()
        var isUnfinished = false
        _ = catchUpPhotoJournal(stopRequested: {
            isUnfinished = isOver(Date().timeIntervalSince(startedAt))
            return isUnfinished
        })
        return !isUnfinished
    }

    /// Returns false when the history is too long to let the user wait for it.
    func readPhotoJournalBriefly() -> Bool {
        readPhotoJournal { $0 >= 2 }
    }

    /// What can be checked while older changes are still unread: new photos, and
    /// the changes read so far. Call while holding ServerAssetVerificationGate.
    func photoWorkBeforeOlderChanges() -> [String] {
        Self.foregroundChangeQueue.sync {
            do {
                let added = try BackgroundUploadDatabase.shared.addNewPhotos(LibraryPhoto.lastAdded())
                logInfo("Many photo library changes are unread; checking new photos first: new=\(added)", category: .hash)
            } catch {
                logError("Could not look for new photos: \(error.localizedDescription)", category: .hash)
            }
            return visibleForegroundPendingIdentifiers()
        }
    }

    /// Reads the rest of a long change history, but lets syncs and checks that wait
    /// for the same gate go first.
    func readOlderPhotoChanges() async {
        let startedAt = Date()
        var turns = 0
        var isFinished = false
        while !isFinished {
            await AppRuntimeState.shared.waitUntilForeground()
            await ServerAssetVerificationGate.shared.acquire()
            // Every turn has to get somewhere, however many are waiting.
            isFinished = readPhotoJournal { $0 >= 0.3 && ServerAssetVerificationGate.shared.hasWaiters }
            await ServerAssetVerificationGate.shared.release()
            turns += 1
        }
        let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
        logInfo("Older photo library changes read: turns=\(turns), elapsed=\(elapsed)s", category: .hash)
    }

    /// Bounds restarts when the extension keeps advancing the shared cursor
    /// while this replay runs; it applies the foreground effects itself then.
    private static let maxCursorMoveRestarts = 3

    private func prepareForegroundPhotoWorkLocked(
        allowRealign: Bool = true,
        cursorMoveRestarts: Int = 0,
        stopRequested: (() -> Bool)? = nil
    ) -> ForegroundPhotoWork {
            // Only a background task passes `stopRequested`.
            let isBackgroundCatchUp = stopRequested != nil
            let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard authorization == .authorized || authorization == .limited else {
                return .unavailable
            }

            // PhotoKit Limited Photos can change its visible selection without
            // a trustworthy full-library deletion set. Never advance the full
            // cursor while the app has partial access.
            if authorization == .limited {
                return .fallbackSnapshot(allAssetSnapshots())
            }

            let db = DatabaseManager.shared
            guard let tokenData = db.loadForegroundPhotoToken() else {
                // Only a genuinely absent checkpoint is a first-time upgrade.
                // Keep old evidence and build the cheap ID-only inventory.
                let work = bootstrapForegroundPhotoWork()
                if case .incremental = work {
                    // Leave realignment to a later launch: its full version
                    // comparison should follow this launch's version backfill.
                    return prepareForegroundPhotoWorkLocked(allowRealign: false)
                }
                return work
            }
            guard let token = try? NSKeyedUnarchiver.unarchivedObject(
                ofClass: PHPersistentChangeToken.self, from: tokenData
            ) else {
                guard !isBackgroundCatchUp else { return .unavailable }
                // A corrupt existing cursor may hide offline content edits:
                // rebuild version evidence rather than silently trusting it.
                logWarning("Foreground PhotoKit checkpoint unreadable; validating all versions", category: .hash)
                return rebuildExpiredForegroundPhotoHistory()
            }

            if allowRealign,
               let backgroundTokenData = db.loadBackgroundPhotoToken(),
               backgroundTokenData != tokenData,
               let realigned = realignForegroundCursor(to: backgroundTokenData) {
                return realigned
            }

            // Existing installations have a cursor but no complete local ID
            // inventory. Seed the lightweight membership once, then replay
            // the OLD cursor: changes during the scan cannot be missed.
            let needsInventoryBootstrap = !db.isLocalPhotoInventoryReady()
            if needsInventoryBootstrap {
                guard bootstrapLocalPhotoInventory() else {
                    logWarning("Local PhotoKit inventory bootstrap incomplete; retry on next run", category: .hash)
                    return .unavailable
                }
            }

            do {
                let fetchStartedAt = Date()
                let changes = try PHPhotoLibrary.shared().fetchPersistentChanges(since: token)
                let fetchElapsed = Date().timeIntervalSince(fetchStartedAt)
                var processedBatches = 0
                var touchedAssets = 0
                var insertedCount = 0
                var updatedCount = 0
                var deletedCount = 0
                var emptyAssetBatches = 0
                var uniqueUpdatedIdentifiers = Set<String>()
                var sampleIdentifiersLogged = 0
                var window = PhotoChangeWindow()
                var committedWindows = 0
                var fetchedSnapshotCount = 0
                var totalPhotoKitElapsed: TimeInterval = 0
                var totalSQLiteElapsed: TimeInterval = 0
                var totalDetailsElapsed: TimeInterval = 0
                var totalTokenArchiveElapsed: TimeInterval = 0
                var totalAdjustmentVersionElapsed: CFTimeInterval = 0
                var totalSnapshotElapsed: CFTimeInterval = 0
                var totalDiagnosticSnapshotsElapsed: CFTimeInterval = 0
                var totalFetchElapsed: CFTimeInterval = 0
                var totalIdentifierSetElapsed: CFTimeInterval = 0
                var totalJournalIterateElapsed: CFTimeInterval = 0
                var unresolvedLookups = 0
                let replayStartedAt = Date()
                var progressPublishedAt = replayStartedAt

                // Apply a bounded window using PhotoKit's latest PHAsset state.
                // Keeping the cursor in the same SQLite transaction as pending
                // identifiers prevents crashes from skipping unprocessed assets.
                var expectedTokenData = tokenData
                var backgroundCursorWindows = 0

                func flushWindow() -> ForegroundPhotoCommitResult {
                    guard window.hasPending else { return .committed(advancedBackgroundCursor: false) }
                    // Encode only the last token in this window. If encoding
                    // fails, do not advance the durable cursor past uncommitted
                    // work; the caller falls back to the safe full scan.
                    let tokenStartedAt = Date()
                    let tokenData: Data
                    do {
                        guard let encoded = try window.serializedTokenData() else {
                            logError("Foreground PhotoKit window has no checkpoint token", category: .hash)
                            return .failed
                        }
                        tokenData = encoded
                    } catch {
                        logError("Failed to encode foreground PhotoKit checkpoint: \(error.localizedDescription)", category: .hash)
                        return .failed
                    }
                    totalTokenArchiveElapsed += Date().timeIntervalSince(tokenStartedAt)
                    let startedAt = Date()
                    let options = PHFetchOptions.includingAllBurstAssets()
                    options.includeHiddenAssets = true
                    options.wantsIncrementalChangeDetails = false
                    let identifiers = Array(window.affectedIdentifiers)
                    var snapshots: [PhotoAssetSnapshot] = []
                    snapshots.reserveCapacity(identifiers.count)
                    var windowAdjustmentVersionElapsed: CFTimeInterval = 0
                    var windowSnapshotElapsed: CFTimeInterval = 0
                    var windowDiagnosticSnapshotsElapsed: CFTimeInterval = 0
                    var diagnosticSnapshotCount = 0
                    // A single persistent-change batch can contain thousands of
                    // IDs even though the window caps distinct identifiers.
                    // Bound native PHFetchResult allocations without splitting
                    // the atomic SQLite cursor+work transaction.
                    for start in stride(from: 0, to: identifiers.count, by: 300) {
                        let end = min(start + 300, identifiers.count)
                        // Larger coalescing windows still keep native PhotoKit
                        // objects short-lived. Only value snapshots survive.
                        autoreleasepool {
                            let fetched = PHAsset.fetchAssets(
                                withLocalIdentifiers: Array(identifiers[start..<end]),
                                options: options
                            )
                            PhotoLibraryEnumeration.forEach(in: fetched) { asset, _ in
                                let versionStartedAt = CFAbsoluteTimeGetCurrent()
                                let adjustmentVersion = PhotoAssetAdjustmentVersion.make(for: asset)
                                let snapshotStartedAt = CFAbsoluteTimeGetCurrent()
                                windowAdjustmentVersionElapsed += snapshotStartedAt - versionStartedAt
                                // Match the first visible snapshots that
                                // applyForegroundPhotoChanges logs in detail.
                                let isHidden = asset.isHidden
                                let includeDiagnostics = !isHidden &&
                                    diagnosticSnapshotCount < PhotoAssetSnapshot.diagnosticDetailLimit
                                if includeDiagnostics { diagnosticSnapshotCount += 1 }
                                snapshots.append(PhotoAssetSnapshot(
                                    asset: asset,
                                    isHidden: isHidden,
                                    adjustmentVersion: adjustmentVersion,
                                    includeDiagnostics: includeDiagnostics
                                ))
                                let snapshotElapsed = CFAbsoluteTimeGetCurrent() - snapshotStartedAt
                                if includeDiagnostics {
                                    windowDiagnosticSnapshotsElapsed += snapshotElapsed
                                } else {
                                    windowSnapshotElapsed += snapshotElapsed
                                }
                            }
                        }
                    }
                    let photoKitElapsed = Date().timeIntervalSince(startedAt)
                    totalPhotoKitElapsed += photoKitElapsed
                    totalAdjustmentVersionElapsed += windowAdjustmentVersionElapsed
                    totalSnapshotElapsed += windowSnapshotElapsed
                    totalDiagnosticSnapshotsElapsed += windowDiagnosticSnapshotsElapsed
                    let windowFetchElapsed = max(
                        0,
                        photoKitElapsed - windowAdjustmentVersionElapsed
                            - windowSnapshotElapsed - windowDiagnosticSnapshotsElapsed
                    )
                    totalFetchElapsed += windowFetchElapsed
                    fetchedSnapshotCount += snapshots.count
                    unresolvedLookups += max(0, identifiers.count - snapshots.count)
                    let result = db.commitForegroundPhotoJournalWindow(
                        range: window.journalRange(snapshots: snapshots),
                        snapshots: snapshots,
                        expectedTokenData: expectedTokenData,
                        tokenData: tokenData
                    )
                    switch result {
                    case .committed(let advancedBackgroundCursor):
                        if advancedBackgroundCursor { backgroundCursorWindows += 1 }
                    case .cursorMoved:
                        return result
                    case .failed:
                        logError("Failed to atomically persist foreground PhotoKit delta", category: .database)
                        return result
                    }
                    expectedTokenData = tokenData
                    committedWindows += 1
                    let totalElapsed = Date().timeIntervalSince(startedAt)
                    totalSQLiteElapsed += max(0, totalElapsed - photoKitElapsed)
                    if totalElapsed >= 1 || identifiers.count >= 300 {
                        logDebug(
                            "Foreground PhotoKit window: events=\(window.changeCount), " +
                            "changedIDs=\(identifiers.count), fetched=\(snapshots.count), " +
                            "photoKit=\(String(format: "%.3f", photoKitElapsed))s " +
                            "(fetch=\(String(format: "%.3f", windowFetchElapsed))s, " +
                            "adjustmentVersion=\(String(format: "%.3f", windowAdjustmentVersionElapsed))s, " +
                            "snapshot=\(String(format: "%.3f", windowSnapshotElapsed))s, " +
                            "diagnosticSnapshots=\(String(format: "%.3f", windowDiagnosticSnapshotsElapsed))s), " +
                            "sqlite=\(String(format: "%.3f", totalElapsed - photoKitElapsed))s",
                            category: .hash
                        )
                    }
                    window.reset()
                    return result
                }

                // nil once the window is durable; otherwise the work to return.
                func finish(_ result: ForegroundPhotoCommitResult) -> ForegroundPhotoWork? {
                    switch result {
                    case .committed:
                        return nil
                    case .cursorMoved:
                        guard cursorMoveRestarts < Self.maxCursorMoveRestarts else {
                            guard !isBackgroundCatchUp else { return .unavailable }
                            logDebug("Foreground PhotoKit cursor keeps moving; leaving the journal tail to the extension, which applies foreground effects in lockstep", category: .hash)
                            return .incremental(visibleForegroundPendingIdentifiers())
                        }
                        logDebug("Foreground PhotoKit cursor advanced by extension; restarting replay", category: .hash)
                        return prepareForegroundPhotoWorkLocked(
                            allowRealign: false,
                            cursorMoveRestarts: cursorMoveRestarts + 1,
                            stopRequested: stopRequested
                        )
                    case .failed:
                        guard !isBackgroundCatchUp else { return .unavailable }
                        _ = db.invalidateLocalPhotoInventory()
                        return .fallbackSnapshot(allAssetSnapshots(includingHidden: true))
                    }
                }

                var changeIterator = changes.makeIterator()
                var stopped = false
                while true {
                    if stopRequested?() == true {
                        stopped = true
                        break
                    }
                    let iterateStartedAt = CFAbsoluteTimeGetCurrent()
                    let nextChange = changeIterator.next()
                    totalJournalIterateElapsed += CFAbsoluteTimeGetCurrent() - iterateStartedAt
                    guard let change = nextChange else { break }
                    let detailsStartedAt = Date()
                    let details = try change.changeDetails(for: .asset)
                    totalDetailsElapsed += Date().timeIntervalSince(detailsStartedAt)
                    // Each property access bridges a fresh Swift Set from PhotoKit;
                    // read every identifier set exactly once per change.
                    let identifierSetStartedAt = CFAbsoluteTimeGetCurrent()
                    let inserted = details.insertedLocalIdentifiers
                    let updated = details.updatedLocalIdentifiers
                    let deleted = details.deletedLocalIdentifiers
                    totalIdentifierSetElapsed += CFAbsoluteTimeGetCurrent() - identifierSetStartedAt
                    let affected = inserted.union(updated).subtracting(deleted)

                    // Never merge a deletion with a later reinsertion of the
                    // same identifier.
                    if window.requiresFlushBefore(adding: affected),
                       let work = finish(flushWindow()) {
                        return work
                    }

                    window.append(affected: affected, updated: updated, deleted: deleted, token: change.changeToken)
                    uniqueUpdatedIdentifiers.formUnion(updated)

                    processedBatches += 1
                    if Date().timeIntervalSince(progressPublishedAt) >= 0.5 {
                        progressPublishedAt = Date()
                        publishForegroundChangesRead(processedBatches)
                    }
                    touchedAssets += affected.count + deleted.count
                    insertedCount += inserted.count
                    updatedCount += updated.count
                    deletedCount += deleted.count
                    if affected.isEmpty && deleted.isEmpty {
                        emptyAssetBatches += 1
                    }

                    for identifier in inserted {
                        guard sampleIdentifiersLogged < 10 else { break }
                        logDebug("Foreground PhotoKit inserted: asset=\(identifier)", category: .hash)
                        sampleIdentifiersLogged += 1
                    }
                    for identifier in updated {
                        guard sampleIdentifiersLogged < 10 else { break }
                        logDebug("Foreground PhotoKit updated: asset=\(identifier)", category: .hash)
                        sampleIdentifiersLogged += 1
                    }

                    // Empty-asset events and unrelated deletions only advance
                    // the in-memory checkpoint. A conflicting delete/reinsert
                    // has already triggered its own ordering-barrier flush.
                    if window.shouldFlush, let work = finish(flushWindow()) {
                        return work
                    }
                }
                if let work = finish(flushWindow()) {
                    return work
                }
                if processedBatches > 0 {
                    let replayElapsed = Date().timeIntervalSince(replayStartedAt)
                    let unattributedElapsed = max(
                        0,
                        replayElapsed - totalJournalIterateElapsed - totalDetailsElapsed - totalIdentifierSetElapsed
                            - totalTokenArchiveElapsed - totalPhotoKitElapsed - totalSQLiteElapsed
                    )
                    logInfo(
                        "Foreground PhotoKit delta: \(processedBatches) batch(es), \(touchedAssets) changed assets (inserted=\(insertedCount), updated=\(updatedCount), deleted=\(deletedCount)); emptyAssetBatches=\(emptyAssetBatches), uniqueUpdated=\(uniqueUpdatedIdentifiers.count), repeatedUpdateEvents=\(updatedCount - uniqueUpdatedIdentifiers.count), resourceSnapshots=\(fetchedSnapshotCount), unresolvedLookups=\(unresolvedLookups), sqliteWindows=\(committedWindows), backgroundCursorWindows=\(backgroundCursorWindows), journalFetch=\(String(format: "%.3f", fetchElapsed))s, journalIterate=\(String(format: "%.3f", totalJournalIterateElapsed))s, changeDetails=\(String(format: "%.3f", totalDetailsElapsed))s, identifierSets=\(String(format: "%.3f", totalIdentifierSetElapsed))s, tokenArchive=\(String(format: "%.3f", totalTokenArchiveElapsed))s, photoKit=\(String(format: "%.3f", totalPhotoKitElapsed))s (fetch=\(String(format: "%.3f", totalFetchElapsed))s, adjustmentVersion=\(String(format: "%.3f", totalAdjustmentVersionElapsed))s, snapshot=\(String(format: "%.3f", totalSnapshotElapsed))s, diagnosticSnapshots=\(String(format: "%.3f", totalDiagnosticSnapshotsElapsed))s), sqlite=\(String(format: "%.3f", totalSQLiteElapsed))s, unattributed=\(String(format: "%.3f", unattributedElapsed))s, elapsed=\(String(format: "%.3f", replayElapsed))s",
                        category: .hash
                    )
                }
                if stopped { return .unavailable }
                // Reconciling the pending backlog cannot be interrupted, and a
                // background task has no use for the identifiers.
                guard !isBackgroundCatchUp else { return .incremental([]) }
                // Version backfill runs on the serialized queue after this replay.
                let pendingStartedAt = Date()
                let pendingIdentifiers = visibleForegroundPendingIdentifiers()
                logDebug(
                    "Foreground PhotoKit post-replay: baseline=deferred, " +
                    "pendingReconciliation=\(String(format: "%.1f", Date().timeIntervalSince(pendingStartedAt)))s, " +
                    "queued=\(pendingIdentifiers.count)",
                    category: .hash
                )
                // Existing installations seed IDs BEFORE replaying the old
                // PhotoKit token. Do not advertise readiness until replay wins.
                if needsInventoryBootstrap && !db.finishLocalPhotoInventoryBootstrap() {
                    logError("Failed to finalize local PhotoKit inventory", category: .database)
                    return .unavailable
                }
                return .incremental(pendingIdentifiers)
            } catch let error as NSError
                where error.domain == PHPhotosErrorDomain &&
                    (error.code == PHPhotosError.persistentChangeTokenExpired.rawValue ||
                     error.code == PHPhotosError.persistentChangeDetailsUnavailable.rawValue) {
                guard !isBackgroundCatchUp else { return .unavailable }
                logWarning("Foreground PhotoKit history expired; rebuilding version evidence", category: .hash)
                return rebuildExpiredForegroundPhotoHistory()
            } catch {
                logWarning("Foreground PhotoKit delta unavailable: \(error.localizedDescription)", category: .hash)
                guard !isBackgroundCatchUp else { return .unavailable }
                _ = db.invalidateLocalPhotoInventory()
                return .fallbackSnapshot(allAssetSnapshots(includingHidden: true))
            }
    }

    /// A delayed extension event may re-enqueue previously hidden assets.
    /// Check only pending IDs, never the whole library, and retain
    /// temporarily unavailable IDs for a subsequent pass.
    private func visibleForegroundPendingIdentifiers() -> [String] {
        let startedAt = Date()
        let db = DatabaseManager.shared
        // The journal has already reconciled changed assets and updated the
        // inventory. A visible pending ID without a hash or receipt has no
        // existing version evidence to invalidate, so it can go straight to
        // the hash pipeline without another PhotoKit resource enumeration.
        // On an incomplete inventory or SQL error, retain the old full check.
        let classified = db.isLocalPhotoInventoryReady()
            ? db.classifyForegroundPendingIdentifiers()
            : nil
        let knownVisible = classified?.visibleWithoutEvidence ?? []
        let knownHidden = classified?.hidden ?? []
        let needsPhotoKit = classified?.needsPhotoKit
            ?? db.getPendingForegroundPhotoIdentifiers()
        guard !knownVisible.isEmpty || !knownHidden.isEmpty || !needsPhotoKit.isEmpty else {
            return []
        }

        if !knownHidden.isEmpty && !db.discardForegroundPendingIdentifiers(knownHidden) {
            // Do not hand off stale hidden work if its durable cleanup failed.
            logWarning("Failed to discard known-hidden foreground pending work", category: .hash)
            return []
        }

        let options = PHFetchOptions.includingAllBurstAssets()
        options.includeHiddenAssets = true
        var output = knownVisible
        var fetchedVisible = 0
        var missingFromPhotoKit = 0
        var fetchSetupElapsed: TimeInterval = 0
        var snapshotEnumerationElapsed: TimeInterval = 0
        var sqliteReconciliationElapsed: TimeInterval = 0
        // Verify only IDs with an existing hash/receipt or unknown inventory
        // membership. Chunk both native PhotoKit objects AND SQLite writes;
        // do not retain a library-sized array of PHAsset snapshots.
        for start in stride(from: 0, to: needsPhotoKit.count, by: 300) {
            let end = min(start + 300, needsPhotoKit.count)
            let identifiers = Array(needsPhotoKit[start..<end])
            let fetchStartedAt = Date()
            let result = PHAsset.fetchAssets(
                withLocalIdentifiers: identifiers, options: options
            )
            fetchSetupElapsed += Date().timeIntervalSince(fetchStartedAt)
            let enumerationStartedAt = Date()
            var visible = Set<String>()
            var hidden = Set<String>()
            var snapshots = [PhotoAssetSnapshot]()
            snapshots.reserveCapacity(result.count)
            PhotoLibraryEnumeration.forEach(in: result) { asset, _ in
                if asset.isHidden {
                    hidden.insert(asset.localIdentifier)
                } else {
                    visible.insert(asset.localIdentifier)
                    snapshots.append(PhotoAssetSnapshot(
                        asset: asset,
                        includeAdjustmentVersion: true
                    ))
                }
            }
            snapshotEnumerationElapsed += Date().timeIntervalSince(enumerationStartedAt)
            missingFromPhotoKit += max(0, identifiers.count - result.count)
            let reconcileStartedAt = Date()
            if !hidden.isEmpty && !db.discardForegroundPendingIdentifiers(hidden) {
                logWarning("Failed to discard hidden foreground pending work", category: .hash)
                return []
            }
            let retained = db.reconcileForegroundPendingAssets(snapshots: snapshots)
            sqliteReconciliationElapsed += Date().timeIntervalSince(reconcileStartedAt)
            fetchedVisible += visible.count
            output.append(contentsOf: identifiers.filter {
                visible.contains($0) && retained.contains($0)
            })
        }
        logDebug(
            "Foreground pending reconciliation: knownVisible=\(knownVisible.count), " +
            "knownHidden=\(knownHidden.count), verifiedWithPhotoKit=\(needsPhotoKit.count), " +
            "fetchedVisible=\(fetchedVisible), temporarilyMissing=\(missingFromPhotoKit), " +
            "returned=\(output.count), elapsed=\(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s, " +
            "fetchSetup=\(String(format: "%.1f", fetchSetupElapsed))s, " +
            "snapshotEnumeration=\(String(format: "%.1f", snapshotEnumerationElapsed))s, " +
            "sqliteReconciliation=\(String(format: "%.1f", sqliteReconciliationElapsed))s",
            category: .hash
        )
        return output
    }

    /// Identifiers arrive in random order, so every commit rewrites pages all
    /// over the index. Few large commits keep that small in a big library.
    private static let inventoryBatchSize = 5_000

    /// One-time upgrade: only stream PhotoKit IDs + hidden flags in batches.
    /// Never enumerate full PHAssetSnapshot contents or advance the
    /// existing foreground change token here.
    private func bootstrapLocalPhotoInventory() -> Bool {
        let options = PHFetchOptions.includingAllBurstAssets()
        options.includeHiddenAssets = true
        let assets = PHAsset.fetchAssets(with: options)
        let db = DatabaseManager.shared
        guard db.beginLocalPhotoInventoryBootstrap() else { return false }
        publishForegroundBaselineProgress(PhotoKitBaselineProgress(completed: 0, total: assets.count, stage: .inventory))
        defer { publishForegroundBaselineProgress(nil) }
        var processed = 0
        var batch: [(identifier: String, isHidden: Bool, isBurstFrame: Bool)] = []
        batch.reserveCapacity(min(Self.inventoryBatchSize, assets.count))
        var succeeded = true
        let completed = PhotoLibraryEnumeration.forEach(
            in: assets, shouldStop: { !succeeded }
        ) { asset, _ in
            batch.append((asset.localIdentifier, asset.isHidden, asset.isNonRepresentativeBurstFrame))
            processed += 1
            if batch.count == Self.inventoryBatchSize {
                if !db.appendLocalPhotoInventoryBatch(batch) { succeeded = false }
                batch.removeAll(keepingCapacity: true)
                publishForegroundBaselineProgress(PhotoKitBaselineProgress(completed: processed, total: assets.count, stage: .inventory))
            }
        }
        guard completed, succeeded,
              PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
              db.appendLocalPhotoInventoryBatch(batch) else { return false }
        publishForegroundBaselineProgress(PhotoKitBaselineProgress(completed: assets.count, total: assets.count, stage: .inventory))

        // The caller must first replay the old token (including events that
        // arrived during this enumeration) before committing readiness.
        logDebug("Local PhotoKit inventory baseline staged: assets=\(assets.count)", category: .hash)
        return true
    }

    /// Adopts the extension's cursor so later commits from either process advance
    /// both cursors (see `PhotoChangeJournal`). A full snapshot rebuilds
    /// foreground state at that position, which costs one library enumeration
    /// instead of replaying journal history the extension has already ingested.
    /// Returns nil when the cursor cannot be adopted now; the caller then
    /// replays its own cursor.
    private func realignForegroundCursor(to backgroundTokenData: Data) -> ForegroundPhotoWork? {
        guard let token = try? NSKeyedUnarchiver.unarchivedObject(
            ofClass: PHPersistentChangeToken.self, from: backgroundTokenData
        ) else { return nil }
        // An expired extension cursor is rebuilt by the extension itself.
        guard (try? PHPhotoLibrary.shared().fetchPersistentChanges(since: token)) != nil else {
            return nil
        }
        let startedAt = Date()
        let snapshots = allAssetSnapshots(includingHidden: true)
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return nil }
        let result = DatabaseManager.shared.realignForegroundPhotoChanges(
            snapshots: snapshots,
            pendingIdentifiers: Set(PhotoAssetSnapshot.visibleIdentifiers(in: snapshots)),
            backgroundTokenData: backgroundTokenData
        )
        let elapsed = String(format: "%.3f", Date().timeIntervalSince(startedAt))
        switch result {
        case .committed:
            logDebug("Foreground PhotoKit cursor realigned with extension: assets=\(snapshots.count), elapsed=\(elapsed)s", category: .hash)
            return prepareForegroundPhotoWorkLocked(allowRealign: false)
        case .cursorMoved:
            logDebug("Foreground PhotoKit realign skipped: extension cursor moved during snapshot", category: .hash)
            return nil
        case .failed:
            logWarning("Foreground PhotoKit realign failed; replaying own cursor", category: .hash)
            return nil
        }
    }

    /// An expired token is different from a first-time upgrade: the unseen
    /// edits must be checked against all stored adjustment versions before
    /// establishing a new checkpoint.
    private func rebuildExpiredForegroundPhotoHistory() -> ForegroundPhotoWork {
        do {
            let tokenData = try NSKeyedArchiver.archivedData(
                withRootObject: PHPhotoLibrary.shared().currentChangeToken,
                requiringSecureCoding: true
            )
            let snapshots = allAssetSnapshots(includingHidden: true)
            guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                  DatabaseManager.shared.applyForegroundPhotoChanges(
                    snapshots: snapshots,
                    pendingIdentifiers: Set(PhotoAssetSnapshot.visibleIdentifiers(in: snapshots)),
                    deletedIdentifiers: [],
                    tokenData: tokenData,
                    bootstrap: true
                  ) else {
                _ = DatabaseManager.shared.invalidateLocalPhotoInventory()
                return .unavailable
            }
            return .incremental(visibleForegroundPendingIdentifiers())
        } catch {
            logWarning("Could not re-establish expired PhotoKit history: \(error.localizedDescription)", category: .hash)
            _ = DatabaseManager.shared.invalidateLocalPhotoInventory()
            return .unavailable
        }
    }

    private func bootstrapForegroundPhotoWork() -> ForegroundPhotoWork {
        logInfo("Foreground PhotoKit bootstrap started", category: .hash)
        // Capture BEFORE the full scan: edits during enumeration must replay
        // on the next delta, not disappear behind the checkpoint.
        do {
            let tokenData = try NSKeyedArchiver.archivedData(
                withRootObject: PHPhotoLibrary.shared().currentChangeToken,
                requiringSecureCoding: true
            )
            guard bootstrapLocalPhotoInventory(),
                  PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                  DatabaseManager.shared.commitInitialForegroundPhotoBootstrap(tokenData: tokenData) else {
                logError("Lightweight PhotoKit inventory bootstrap failed; retrying later", category: .database)
                _ = DatabaseManager.shared.invalidateLocalPhotoInventory()
                return .unavailable
            }
            logInfo("Initial PhotoKit inventory checkpoint committed without invalidating old hashes", category: .hash)
            return .incremental([])
        } catch {
            logWarning("Could not capture foreground PhotoKit change token: \(error.localizedDescription)", category: .hash)
            _ = DatabaseManager.shared.invalidateLocalPhotoInventory()
            return .unavailable
        }
    }

    private func triggerFavoriteSync() async {
        await FavoriteSyncService.shared.syncFavoriteChanges()
    }
    
    func getAssetResources(for asset: PHAsset) -> [PHAssetResource] {
        return PHAssetResource.assetResources(for: asset)
    }
    
    func hasRAWResource(_ asset: PHAsset) -> Bool {
        let resources = getAssetResources(for: asset)
        return resources.contains { resource in
            let uti = resource.uniformTypeIdentifier.lowercased()
            return uti.contains("raw") || 
                   uti.contains("dng") || 
                   uti.contains("arw") || 
                   uti.contains("cr2") || 
                   uti.contains("cr3") ||
                   uti.contains("nef") ||
                   uti.contains("raf") ||
                   uti.contains("orf") ||
                   uti.contains("rw2")
        }
    }
    
    func getUploadableResources(for asset: PHAsset) -> [PHAssetResource] {
        let resources = getAssetResources(for: asset)
        
        var jpegResource: PHAssetResource?
        var rawResource: PHAssetResource?
        var videoResource: PHAssetResource?
        
        for resource in resources {
            let uti = resource.uniformTypeIdentifier.lowercased()
            
            let isRAW = uti.contains("raw-image") ||
                        uti.contains("dng") ||
                        uti.contains("arw") ||
                        uti.contains("cr2") ||
                        uti.contains("cr3") ||
                        uti.contains("nef") ||
                        uti.contains("raf") ||
                        uti.contains("orf") ||
                        uti.contains("rw2") ||
                        resource.type == .alternatePhoto
            
            let isVideo = resource.type == .video ||
                          resource.type == .fullSizeVideo ||
                          uti.contains("video") ||
                          uti.contains("movie")
            
            let isMainPhoto = (resource.type == .photo || resource.type == .fullSizePhoto) && !isRAW
            
            if isRAW {
                if rawResource == nil || resource.type == .fullSizePhoto {
                    rawResource = resource
                }
            } else if isVideo {
                // Edited assets also list the rendered video; prefer it so an
                // edited Live Photo still links to the matching motion.
                if videoResource == nil || resource.type == .fullSizeVideo
                    || resource.type == .fullSizePairedVideo {
                    videoResource = resource
                }
            } else if isMainPhoto {
                if jpegResource == nil || resource.type == .fullSizePhoto {
                    jpegResource = resource
                }
            }
        }
        
        var uploadableResources: [PHAssetResource] = []
        
        if let jpeg = jpegResource {
            uploadableResources.append(jpeg)
        }
        
        if let raw = rawResource {
            uploadableResources.append(raw)
        }
        
        if let video = videoResource {
            uploadableResources.append(video)
        }
        
        if uploadableResources.isEmpty, let firstResource = resources.first {
            uploadableResources.append(firstResource)
        }
        
        return uploadableResources
    }
    
    func isRAWResource(_ resource: PHAssetResource) -> Bool {
        let uti = resource.uniformTypeIdentifier.lowercased()
        return uti.contains("raw-image") ||
               uti.contains("dng") ||
               uti.contains("arw") ||
               uti.contains("cr2") ||
               uti.contains("cr3") ||
               uti.contains("nef") ||
               uti.contains("raf") ||
               uti.contains("orf") ||
               uti.contains("rw2") ||
               resource.type == .alternatePhoto
    }
    
    func getThumbnail(for asset: PHAsset, targetSize: CGSize = CGSize(width: 200, height: 200), completion: @escaping (UIImage?) -> Void) {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = true
        options.isSynchronous = false
        
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: targetSize,
            contentMode: .aspectFill,
            options: options
        ) { image, _ in
            completion(image)
        }
    }
    
    func getMimeType(for resource: PHAssetResource) -> String {
        let uti = resource.uniformTypeIdentifier.lowercased()
        
        if uti.contains("jpeg") || uti.contains("jpg") {
            return "image/jpeg"
        } else if uti.contains("png") {
            return "image/png"
        } else if uti.contains("heic") || uti.contains("heif") {
            return "image/heic"
        } else if uti.contains("gif") {
            return "image/gif"
        } else if uti.contains("webp") {
            return "image/webp"
        } else if uti.contains("tiff") {
            return "image/tiff"
        }
        
        if uti.contains("dng") {
            return "image/x-adobe-dng"
        } else if uti.contains("arw") {
            return "image/x-sony-arw"
        } else if uti.contains("cr2") {
            return "image/x-canon-cr2"
        } else if uti.contains("cr3") {
            return "image/x-canon-cr3"
        } else if uti.contains("nef") {
            return "image/x-nikon-nef"
        } else if uti.contains("raf") {
            return "image/x-fuji-raf"
        } else if uti.contains("orf") {
            return "image/x-olympus-orf"
        } else if uti.contains("rw2") {
            return "image/x-panasonic-rw2"
        } else if uti.contains("raw") {
            return "image/x-raw"
        }
        
        if uti.contains("mpeg4") || uti.contains("mp4") {
            return "video/mp4"
        } else if uti.contains("quicktime") || uti.contains("mov") {
            return "video/quicktime"
        } else if uti.contains("avi") {
            return "video/x-msvideo"
        }
        
        return "application/octet-stream"
    }
    
    func getFilename(for resource: PHAssetResource) -> String {
        return resource.resolvedFilename()
    }
}

/// Runs `work` on `queue` and waits at most `timeout` for its result. Waiting
/// on a `DispatchWorkItem` donates the caller's QoS to the item, unlike a
/// semaphore, so the waited-on work runs at the caller's priority instead of
/// causing an inversion. On timeout the work still runs to completion; its
/// result is discarded.
enum BoundedQueueLookup {
    private final class ResultBox<T>: @unchecked Sendable {
        var value: T?
    }

    static func run<T>(
        on queue: DispatchQueue,
        timeout: DispatchTimeInterval,
        _ work: @escaping () -> T
    ) -> T? {
        let box = ResultBox<T>()
        let item = DispatchWorkItem {
            box.value = work()
        }
        queue.async(execute: item)
        // A successful wait orders the item's write before this read; after a
        // timeout the box is never read.
        guard item.wait(timeout: .now() + timeout) == .success else { return nil }
        return box.value
    }
}
