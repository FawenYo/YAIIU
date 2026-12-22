import SwiftUI
import Photos
import os.lock

final class RAWFormatChecker {
    static let shared = RAWFormatChecker()
    
    private static let rawIdentifiers: Set<String> = [
        "raw-image", "dng", "arw", "cr2", "cr3", "nef", "raf", "orf", "rw2"
    ]
    
    private var cache: [String: Bool] = [:]
    private var revisions: [String: UInt64] = [:]
    private var globalRevision: UInt64 = 0
    private var cacheLock = os_unfair_lock()
    /// Bound PhotoKit metadata work even when the user rapidly scrolls past
    /// thousands of uncached assets. Cancelled operations skip the lookup.
    private let inspectionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.fawenyo.yaiiu.raw-resource-inspection"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    
    private init() {}

    /// Enqueue only a local identifier: queued work must not retain a PHAsset.
    /// The caller owns cancellation when its thumbnail leaves the viewport.
    @discardableResult
    func checkRAWStatus(
        for assetIdentifier: String,
        completion: @escaping (Bool) -> Void
    ) -> Operation? {
        if let cached = getCachedRAWStatus(for: assetIdentifier) {
            DispatchQueue.main.async { completion(cached) }
            return nil
        }

        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let self, operation?.isCancelled == false else { return }
            autoreleasepool {
                let result = PHAsset.fetchAssets(
                    withLocalIdentifiers: [assetIdentifier], options: nil
                )
                guard let asset = result.firstObject,
                      operation?.isCancelled == false else { return }
                let resources = PHAssetResource.assetResources(for: asset)
                guard operation?.isCancelled == false else { return }
                let hasRAW = self.hasRAWResource(
                    for: assetIdentifier, resources: resources
                )
                DispatchQueue.main.async { [weak operation] in
                    guard operation?.isCancelled == false else { return }
                    completion(hasRAW)
                }
            }
        }
        inspectionQueue.addOperation(operation)
        return operation
    }
    
    static func isRAWResource(_ resource: PHAssetResource) -> Bool {
        if resource.type == .alternatePhoto {
            return true
        }
        
        let uti = resource.uniformTypeIdentifier.lowercased()
        return rawIdentifiers.contains { uti.contains($0) }
    }
    
    func hasRAWResource(for assetIdentifier: String, resources: [PHAssetResource]) -> Bool {
        os_unfair_lock_lock(&cacheLock)
        let revision = revisions[assetIdentifier] ?? 0
        let fullRevision = globalRevision
        if let cached = cache[assetIdentifier] {
            os_unfair_lock_unlock(&cacheLock)
            return cached
        }
        os_unfair_lock_unlock(&cacheLock)
        
        let hasRAW = resources.contains { Self.isRAWResource($0) }
        
        os_unfair_lock_lock(&cacheLock)
        // Avoid a stale in-flight resource inspection repopulating an edited asset.
        if revisions[assetIdentifier, default: 0] == revision &&
           globalRevision == fullRevision {
            cache[assetIdentifier] = hasRAW
        }
        os_unfair_lock_unlock(&cacheLock)
        
        return hasRAW
    }
    
    func getCachedRAWStatus(for assetIdentifier: String) -> Bool? {
        os_unfair_lock_lock(&cacheLock)
        defer { os_unfair_lock_unlock(&cacheLock) }
        return cache[assetIdentifier]
    }
    
    func invalidateCachedStatus(for localIdentifier: String) {
        os_unfair_lock_lock(&cacheLock)
        revisions[localIdentifier, default: 0] &+= 1
        cache.removeValue(forKey: localIdentifier)
        os_unfair_lock_unlock(&cacheLock)
    }

    func clearCache() {
        os_unfair_lock_lock(&cacheLock)
        globalRevision &+= 1
        cache.removeAll()
        revisions.removeAll()
        os_unfair_lock_unlock(&cacheLock)
    }
}

struct PhotoThumbnailView: View {
    let asset: PHAsset
    let isSelected: Bool
    let isSelectionMode: Bool
    let syncStatus: PhotoSyncStatus
    let namespace: Namespace.ID?
    let refreshToken: UUID?
    let targetSize: CGSize
    /// Non-nil only when this photo was edited in the latest PhotoKit fetch.
    let editGeneration: Int?
    /// When true, this view is the source of the matched geometry effect.
    /// Set to false when the detail view is showing to avoid duplicate sources.
    let isGeometrySource: Bool
    
    @State private var thumbnail: UIImage?
    /// Whether `thumbnail` is a full-quality image rather than a placeholder.
    @State private var isThumbnailSharp = false
    @State private var hasRAW: Bool = false
    /// Fast-format placeholder request, cancelled when the cell leaves or reloads.
    @State private var fastRequestID: PHImageRequestID?
    @State private var rawCheckOperation: Operation?
    @State private var thumbnailLoadRevision = 0
    @State private var isViewActive: Bool = false
    @State private var qualityTask: Task<Void, Never>?
    @State private var thumbnailRequestToken: UUID?

    /// Full-quality decodes and RAW lookups start only for cells that stay on
    /// screen this long; fast scrolling shows local placeholders instead.
    private static let qualityRequestDelay: UInt64 = 150_000_000
    /// Waits before retrying a failed full-quality request, one per attempt.
    private static let qualityRetryDelays: [UInt64] = [2_000_000_000, 6_000_000_000]
    
    init(asset: PHAsset, isSelected: Bool, isSelectionMode: Bool, isUploaded: Bool) {
        self.asset = asset
        self.isSelected = isSelected
        self.isSelectionMode = isSelectionMode
        self.syncStatus = isUploaded ? .uploaded : .pending
        self.namespace = nil
        self.refreshToken = nil
        self.targetSize = ThumbnailCache.defaultTargetSize
        self.editGeneration = nil
        self.isGeometrySource = true
    }
    
    init(asset: PHAsset, isSelected: Bool, isSelectionMode: Bool, syncStatus: PhotoSyncStatus) {
        self.asset = asset
        self.isSelected = isSelected
        self.isSelectionMode = isSelectionMode
        self.syncStatus = syncStatus
        self.namespace = nil
        self.refreshToken = nil
        self.targetSize = ThumbnailCache.defaultTargetSize
        self.editGeneration = nil
        self.isGeometrySource = true
    }
    
    init(asset: PHAsset, isSelected: Bool, isSelectionMode: Bool, syncStatus: PhotoSyncStatus, namespace: Namespace.ID?, isGeometrySource: Bool = true) {
        self.asset = asset
        self.isSelected = isSelected
        self.isSelectionMode = isSelectionMode
        self.syncStatus = syncStatus
        self.namespace = namespace
        self.refreshToken = nil
        self.targetSize = ThumbnailCache.defaultTargetSize
        self.editGeneration = nil
        self.isGeometrySource = isGeometrySource
    }
    
    init(asset: PHAsset, isSelected: Bool, isSelectionMode: Bool, syncStatus: PhotoSyncStatus, namespace: Namespace.ID?, refreshToken: UUID?, targetSize: CGSize = ThumbnailCache.defaultTargetSize, editGeneration: Int? = nil, isGeometrySource: Bool = true) {
        self.asset = asset
        self.isSelected = isSelected
        self.isSelectionMode = isSelectionMode
        self.syncStatus = syncStatus
        self.namespace = namespace
        self.refreshToken = refreshToken
        self.targetSize = targetSize
        self.editGeneration = editGeneration
        self.isGeometrySource = isGeometrySource
    }
    
    var body: some View {
        // The grid sizes each cell; a per-cell GeometryReader only added layout passes.
        Group {
            ZStack(alignment: .topTrailing) {
                // Thumbnail Image
                thumbnailImage
                
                // Bottom-left badges: video duration and favorite indicator
                VStack {
                    Spacer()
                    HStack(spacing: 4) {
                        // Read from the asset: metadata-only PhotoKit changes (favorite
                        // toggles) rebind a fresh PHAsset without reloading the thumbnail.
                        if asset.mediaType == .video {
                            HStack(spacing: 2) {
                                Image(systemName: "play.fill")
                                    .font(.caption2)
                                Text(formatDuration(asset.duration))
                                    .font(.caption2)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.6))
                            .cornerRadius(4)
                        }
                        
                        if asset.isFavorite {
                            Image(systemName: "heart.fill")
                                .font(.system(size: 16))
                                .foregroundColor(.white)
                                .shadow(color: .black.opacity(0.5), radius: 2, x: 0, y: 1)
                        }
                        
                        Spacer()
                    }
                    .padding(4)
                }
                
                // RAW Badge
                if hasRAW {
                    VStack {
                        HStack {
                            Text("RAW")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                                .background(Color.orange)
                                .cornerRadius(3)
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(4)
                }
                
                // Sync Status Badge
                syncStatusBadge
                
                // Selection Indicator
                if isSelectionMode {
                    ZStack {
                        Circle()
                            .stroke(Color.white, lineWidth: 2)
                            .frame(width: 24, height: 24)
                            .background(
                                Circle()
                                    .fill(isSelected ? Color.blue : Color.black.opacity(0.3))
                            )
                        
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(.white)
                        }
                    }
                    .padding(6)
                }
                
                // Selection Overlay
                if isSelected {
                    Rectangle()
                        .fill(Color.blue.opacity(0.3))
                }
            }
            // Constrain tap area to visible bounds (aspectRatio .fill may overflow)
            .contentShape(Rectangle())
        }
        .onAppear {
            isViewActive = true
            loadAssetInfo()
        }
        .onDisappear {
            isViewActive = false
            thumbnailLoadRevision &+= 1
            qualityTask?.cancel()
            qualityTask = nil
            rawCheckOperation?.cancel()
            rawCheckOperation = nil
            cancelThumbnailRequest(targetSize: targetSize)
            cancelFastRequest()
            // Release the decoded UIImage as soon as the cell disappears;
            // NSCache (with its own memory budget) handles revisits instead.
            thumbnail = nil
            isThumbnailSharp = false
        }
        .onChange(of: targetSize) { oldSize, _ in
            cancelThumbnailRequest(targetSize: oldSize)
            if isViewActive { loadAssetInfo() }
        }
        .onChange(of: editGeneration) { _, newGeneration in
            // Keep the previous image until the edited preview arrives.
            if newGeneration != nil && isViewActive { loadAssetInfo() }
        }
    }
    
    @ViewBuilder
    private var syncStatusBadge: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                ZStack {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 22, height: 22)
                    
                    switch syncStatus {
                    case .pending:
                        Image(systemName: "cloud")
                            .font(.system(size: 12))
                            .foregroundColor(.gray)
                    
                    case .processing, .checking:
                        ZStack {
                            Image(systemName: "cloud")
                                .font(.system(size: 12))
                                .foregroundColor(.blue)
                            
                            ProgressView()
                                .scaleEffect(0.5)
                                .offset(y: 1)
                        }
                    
                    case .notUploaded:
                        Image(systemName: "icloud.and.arrow.up")
                            .font(.system(size: 11))
                            .foregroundColor(.orange)
                    
                    case .uploaded:
                        Image(systemName: "checkmark.icloud.fill")
                            .font(.system(size: 13))
                            .foregroundColor(.green)
                    
                    case .error:
                        Image(systemName: "exclamationmark.icloud")
                            .font(.system(size: 12))
                            .foregroundColor(.red)
                    }
                }
                .shadow(color: .black.opacity(0.2), radius: 1, x: 0, y: 1)
            }
        }
        .padding(4)
    }
    
    /// Returns the thumbnail image view with optional matched geometry effect
    @ViewBuilder
    private var thumbnailImage: some View {
        if let thumbnail = thumbnail {
            let imageView = Color.clear
                .overlay {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                }
                .clipped()
            
            // Apply matched geometry effect if namespace is provided
            // Use isSource parameter to control which view is the source of the geometry
            if let namespace = namespace {
                let geometryId: String = {
                    if let token = refreshToken {
                        return "\(asset.localIdentifier)_\(token.uuidString)"
                    }
                    return asset.localIdentifier
                }()
                imageView
                    .matchedGeometryEffect(id: geometryId, in: namespace, isSource: isGeometrySource)
            } else {
                imageView
            }
        } else {
            // A static placeholder: one animating spinner per loading cell was
            // measurable main-thread work during fast scrolling.
            Rectangle()
                .fill(Color.gray.opacity(0.3))
        }
    }
    
    private func loadAssetInfo() {
        thumbnailLoadRevision &+= 1
        let revision = thumbnailLoadRevision
        cancelThumbnailRequest(targetSize: targetSize)
        cancelFastRequest()

        qualityTask?.cancel()
        rawCheckOperation?.cancel()
        rawCheckOperation = nil

        let assetIdentifier = asset.localIdentifier
        let cachedRAW = RAWFormatChecker.shared.getCachedRAWStatus(for: assetIdentifier)
        hasRAW = cachedRAW ?? false

        let cache = ThumbnailCache.shared
        let cachedThumbnail = cache.cachedThumbnail(for: assetIdentifier, targetSize: targetSize)
        if let cachedThumbnail {
            thumbnail = cachedThumbnail
            isThumbnailSharp = true
        } else if thumbnail == nil {
            fastRequestID = cache.requestFastThumbnail(for: asset, targetSize: targetSize) { [self] image in
                guard self.isViewActive, self.thumbnailLoadRevision == revision,
                      self.thumbnail == nil, let image else { return }
                self.thumbnail = image
            }
        }
        guard cachedThumbnail == nil || cachedRAW == nil else { return }

        let asset = asset
        let targetSize = targetSize
        qualityTask = Task { @MainActor [self] in
            try? await Task.sleep(nanoseconds: Self.qualityRequestDelay)
            guard !Task.isCancelled, self.isViewActive, self.thumbnailLoadRevision == revision else { return }

            if cachedThumbnail == nil {
                self.requestQualityThumbnail(for: asset, targetSize: targetSize, revision: revision)
            }

            if cachedRAW == nil {
                self.rawCheckOperation = RAWFormatChecker.shared.checkRAWStatus(
                    for: assetIdentifier
                ) { [self] hasRAWResource in
                    guard self.isViewActive, self.thumbnailLoadRevision == revision else { return }
                    self.hasRAW = hasRAWResource
                }
            }
        }
    }

    private func requestQualityThumbnail(for asset: PHAsset, targetSize: CGSize, revision: Int, attempt: Int = 0) {
        thumbnailRequestToken = ThumbnailCache.shared.getThumbnail(for: asset, targetSize: targetSize) { [self] image, isDegraded in
            guard self.isViewActive, self.thumbnailLoadRevision == revision else { return }
            if let image {
                // An edited photo keeps its previous sharp image until the new one is final.
                guard !isDegraded || !self.isThumbnailSharp else { return }
                self.thumbnail = image
                self.isThumbnailSharp = !isDegraded
            } else if !isDegraded, attempt < Self.qualityRetryDelays.count {
                // Without a retry the cell would keep its placeholder until scrolled away.
                self.qualityTask = Task { @MainActor [self] in
                    try? await Task.sleep(nanoseconds: Self.qualityRetryDelays[attempt])
                    guard !Task.isCancelled, self.isViewActive, self.thumbnailLoadRevision == revision else { return }
                    self.requestQualityThumbnail(
                        for: asset, targetSize: targetSize, revision: revision, attempt: attempt + 1
                    )
                }
            }
        }
    }

    private func cancelThumbnailRequest(targetSize: CGSize) {
        guard let token = thumbnailRequestToken else { return }
        thumbnailRequestToken = nil
        ThumbnailCache.shared.cancelThumbnail(token, for: asset.localIdentifier, targetSize: targetSize)
    }

    private func cancelFastRequest() {
        guard let requestID = fastRequestID else { return }
        fastRequestID = nil
        ThumbnailCache.shared.cancelFastThumbnail(requestID)
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

#Preview {
    PhotoThumbnailView(
        asset: PHAsset(),
        isSelected: false,
        isSelectionMode: false,
        isUploaded: false
    )
    .frame(width: 120, height: 120)
}
