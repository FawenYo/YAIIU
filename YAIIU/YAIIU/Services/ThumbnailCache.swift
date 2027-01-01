import Foundation
import UIKit
import Photos
import os.lock

final class ThumbnailCache {
    static let shared = ThumbnailCache()
    /// Fallback for callers without a measured grid width.
    static let defaultTargetSize = CGSize(width: 480, height: 480)

    /// Request the rendered grid cell's pixel size, rounded up to avoid a
    /// new PhotoKit cache key for tiny layout changes. Every extra pixel costs
    /// cache capacity, so stay close to the cell. Cap iPad allocations.
    static func targetSize(forGridCellWidth width: CGFloat, displayScale: CGFloat) -> CGSize {
        guard width > 0, displayScale > 0 else { return defaultTargetSize }
        let requiredPixels = ceil(width * displayScale)
        let side = min(1024, ceil(requiredPixels / 16) * 16)
        return CGSize(width: side, height: side)
    }
    
    private let cache = NSCache<NSString, UIImage>()
    private let cachingImageManager = PHCachingImageManager()
    /// Full-quality cell requests bypass the caching manager: it answered them
    /// with its preheated low-quality image marked as final, leaving cells blurry.
    private let fullQualityManager = PHImageManager.default()
    /// Preheat start/stop calls are synchronous PhotoKit work; keep them off the
    /// main thread, which is saturated by grid layout during fast scrolling.
    private let preheatQueue = DispatchQueue(label: "com.fawenyo.yaiiu.thumbnail-preheat", qos: .userInitiated)
    
    /// `isDegraded` is true for a low-quality preview that a later call replaces.
    /// A nil image with `isDegraded == false` means the request failed.
    typealias ThumbnailHandler = (_ image: UIImage?, _ isDegraded: Bool) -> Void

    private struct PendingRequest {
        /// Assigned before calling PhotoKit, whose callback can run before
        /// `requestImage` returns the PhotoKit ID. A callback may only settle
        /// the entry it belongs to, never a replacement under the same key.
        let id: UUID
        var photoKitID: PHImageRequestID?
        var waiters: [(token: UUID, callback: ThumbnailHandler)]
    }

    private var pendingRequests: [String: PendingRequest] = [:]
    /// A revision changes the cache key without clearing unrelated photos.
    /// Old in-flight PhotoKit results can only populate their obsolete key.
    private var assetRevisions: [String: UInt64] = [:]
    private var fullLibraryRevision: UInt64 = 0
    private var pendingLock = os_unfair_lock()
    
    private init() {
        cache.countLimit = 200
        cache.totalCostLimit = 50 * 1024 * 1024
        
        cachingImageManager.allowsCachingHighQualityImages = false
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMemoryWarning),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleBackgroundTransition),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    @objc private func handleMemoryWarning() {
        clearCache()
        logWarning("ThumbnailCache cleared due to memory warning", category: .app)
    }
    
    @objc private func handleBackgroundTransition() {
        cache.countLimit = 100
    }
    
    @objc private func handleWillEnterForeground() {
        cache.countLimit = 200
    }
    
    private func key(for localIdentifier: String, targetSize: CGSize) -> String {
        os_unfair_lock_lock(&pendingLock)
        let revision = assetRevisions[localIdentifier] ?? 0
        let libraryRevision = fullLibraryRevision
        os_unfair_lock_unlock(&pendingLock)
        return "\(localIdentifier)_r\(revision)_g\(libraryRevision)_\(Int(targetSize.width))x\(Int(targetSize.height))"
    }

    /// Visible cells compare the exact cache invalidation revision, so
    /// consecutive PhotoKit notifications cannot overwrite each other's edits.
    func contentRevision(for localIdentifier: String) -> PhotoAssetContentRevision {
        os_unfair_lock_lock(&pendingLock)
        defer { os_unfair_lock_unlock(&pendingLock) }
        return PhotoAssetContentRevision(
            library: fullLibraryRevision,
            asset: assetRevisions[localIdentifier] ?? 0
        )
    }

    /// Called for PhotoKit in-place edits before the new fetch is published.
    /// NSCache's existing 50 MB budget will evict unreachable old revisions.
    func invalidateThumbnail(for localIdentifier: String) {
        // Retire requests for the old revision before publishing the new key.
        // Otherwise an iCloud request can continue downloading for an asset
        // whose completed image can never be displayed.
        os_unfair_lock_lock(&pendingLock)
        assetRevisions[localIdentifier, default: 0] &+= 1
        let prefix = "\(localIdentifier)_r"
        // A request invalidated before requestImage returns its ID has none
        // here; startRequest cancels it on registration.
        let keys = pendingRequests.keys.filter { $0.hasPrefix(prefix) }
        let requestIDs = keys.compactMap { pendingRequests.removeValue(forKey: $0)?.photoKitID }
        os_unfair_lock_unlock(&pendingLock)
        for requestID in requestIDs {
            fullQualityManager.cancelImageRequest(requestID)
        }
    }

    /// A nonincremental PhotoKit change does not identify individual edits.
    /// Retire old requests and version every cache key once; normal incremental
    /// updates still invalidate only the photos they actually changed.
    func invalidateAllThumbnails() {
        os_unfair_lock_lock(&pendingLock)
        fullLibraryRevision &+= 1
        assetRevisions.removeAll()
        let requestIDs = pendingRequests.values.compactMap(\.photoKitID)
        pendingRequests.removeAll()
        os_unfair_lock_unlock(&pendingLock)

        for requestID in requestIDs {
            fullQualityManager.cancelImageRequest(requestID)
        }
        cache.removeAllObjects()
        preheatQueue.async { [cachingImageManager] in cachingImageManager.stopCachingImagesForAllAssets() }
    }

    /// Whether an on-screen view is still waiting for its full-quality image.
    var isLoadingThumbnails: Bool {
        os_unfair_lock_lock(&pendingLock)
        defer { os_unfair_lock_unlock(&pendingLock) }
        return !pendingRequests.isEmpty
    }

    func cachedThumbnail(for localIdentifier: String, targetSize: CGSize) -> UIImage? {
        cache.object(forKey: key(for: localIdentifier, targetSize: targetSize) as NSString)
    }

    /// A local-only, fast-format placeholder: never downloads and never decodes
    /// a large derivative, so cells that are flung past stay cheap.
    func requestFastThumbnail(for asset: PHAsset, targetSize: CGSize, completion: @escaping (UIImage?) -> Void) -> PHImageRequestID {
        let options = PHImageRequestOptions()
        options.deliveryMode = .fastFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        return cachingImageManager.requestImage(
            for: asset, targetSize: targetSize, contentMode: .aspectFill, options: options
        ) { image, _ in
            DispatchQueue.main.async { completion(image) }
        }
    }

    private static let previewOptions: PHImageRequestOptions = {
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.deliveryMode = .fastFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        return options
    }()

    /// A small picture from this device, for photos the grid only flies past. Waits
    /// for PhotoKit, which the main thread must not do.
    static func preview(of asset: PHAsset) -> UIImage? {
        autoreleasepool {
            var preview: UIImage?
            PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: 96, height: 96), contentMode: .aspectFill, options: previewOptions
            ) { image, _ in preview = image }
            return preview
        }
    }

    func cancelFastThumbnail(_ requestID: PHImageRequestID) {
        cachingImageManager.cancelImageRequest(requestID)
    }

    /// Returns a token identifying this caller's wait, or nil on a cache hit.
    /// Several views can wait on one PhotoKit request for the same photo
    /// (a recycled and a newly configured cell); each cancels only its own wait.
    @discardableResult
    func getThumbnail(
        for asset: PHAsset,
        targetSize: CGSize = ThumbnailCache.defaultTargetSize,
        completion: @escaping ThumbnailHandler
    ) -> UUID? {
        let cacheKey = key(for: asset.localIdentifier, targetSize: targetSize) as NSString
        
        if let cachedImage = cache.object(forKey: cacheKey) {
            DispatchQueue.main.async {
                completion(cachedImage, false)
            }
            return nil
        }
        
        let keyString = cacheKey as String
        let token = UUID()
        
        os_unfair_lock_lock(&pendingLock)
        if pendingRequests[keyString] != nil {
            pendingRequests[keyString]?.waiters.append((token, completion))
            os_unfair_lock_unlock(&pendingLock)
            return token
        }
        pendingRequests[keyString] = PendingRequest(id: token, waiters: [(token, completion)])
        os_unfair_lock_unlock(&pendingLock)
        
        startRequest(token, for: asset, targetSize: targetSize, cacheKey: cacheKey)
        return token
    }

    /// Preheating stays local-only so offscreen iCloud items are never downloaded.
    private static let preheatOptions: PHImageRequestOptions = {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = false
        options.resizeMode = .exact
        return options
    }()

    /// Visible cells allow the network: without it PhotoKit can report a small
    /// local thumbnail of an iCloud-only photo as the final result.
    private static let visibleRequestOptions: PHImageRequestOptions = {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = true
        options.resizeMode = .exact
        return options
    }()

    private func startRequest(_ id: UUID, for asset: PHAsset, targetSize: CGSize, cacheKey: NSString) {
        let keyString = cacheKey as String
        let photoKitID = fullQualityManager.requestImage(
            for: asset,
            targetSize: targetSize,
            contentMode: .aspectFill,
            options: Self.visibleRequestOptions
        ) { [weak self] image, info in
            guard let self = self,
                  self.key(for: asset.localIdentifier, targetSize: targetSize) == keyString else { return }

            // Our own cancellations remove the entry first, so a cancellation
            // that still finds its entry came from PhotoKit and is a failure.
            let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
            let isDegraded = !isCancelled && (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            let result = isCancelled ? nil : image
            guard result != nil || !isDegraded else { return }

            if let result, !isDegraded {
                let cost: Int
                if let cgImage = result.cgImage {
                    cost = cgImage.bytesPerRow * cgImage.height
                } else {
                    // UIImage.size is in points; NSCache needs the decoded pixel cost.
                    let width = result.size.width * result.scale
                    let height = result.size.height * result.scale
                    cost = Int(width * height * 4)
                }
                self.cache.setObject(result, forKey: cacheKey, cost: cost)
            }

            os_unfair_lock_lock(&self.pendingLock)
            guard let request = self.pendingRequests[keyString], request.id == id else {
                os_unfair_lock_unlock(&self.pendingLock)
                return
            }
            if !isDegraded { self.pendingRequests.removeValue(forKey: keyString) }
            os_unfair_lock_unlock(&self.pendingLock)

            DispatchQueue.main.async {
                for waiter in request.waiters {
                    waiter.callback(result, isDegraded)
                }
            }
        }
        
        os_unfair_lock_lock(&pendingLock)
        let currentRevision = assetRevisions[asset.localIdentifier] ?? 0
        let expectedKey = "\(asset.localIdentifier)_r\(currentRevision)_g\(fullLibraryRevision)_\(Int(targetSize.width))x\(Int(targetSize.height))"
        let ownsEntry = pendingRequests[keyString]?.id == id
        let stillPending = ownsEntry && expectedKey == keyString
        if stillPending {
            pendingRequests[keyString]?.photoKitID = photoKitID
        } else if ownsEntry {
            pendingRequests.removeValue(forKey: keyString)
        }
        os_unfair_lock_unlock(&pendingLock)
        // Covers either invalidation or view cancellation between
        // requestImage() and request-ID registration.
        if !stillPending {
            fullQualityManager.cancelImageRequest(photoKitID)
        }
    }
    
    func cancelThumbnail(_ token: UUID, for assetIdentifier: String, targetSize: CGSize = ThumbnailCache.defaultTargetSize) {
        // A view can disappear after the asset revision changed. Look in any
        // revision of its requested size, not just the current cache key.
        let prefix = "\(assetIdentifier)_r"
        let suffix = "_\(Int(targetSize.width))x\(Int(targetSize.height))"
        var requestIDs: [PHImageRequestID] = []
        os_unfair_lock_lock(&pendingLock)
        for key in Array(pendingRequests.keys) where key.hasPrefix(prefix) && key.hasSuffix(suffix) {
            pendingRequests[key]?.waiters.removeAll { $0.token == token }
            // Cancel PhotoKit work only once no other view is waiting for it.
            if pendingRequests[key]?.waiters.isEmpty == true,
               let requestID = pendingRequests.removeValue(forKey: key)?.photoKitID {
                requestIDs.append(requestID)
            }
        }
        os_unfair_lock_unlock(&pendingLock)
        for requestID in requestIDs {
            fullQualityManager.cancelImageRequest(requestID)
        }
    }
    
    /// Prefetch thumbnails for better scrolling performance
    func prefetchThumbnails(for assets: [PHAsset], targetSize: CGSize = ThumbnailCache.defaultTargetSize) {
        preheatQueue.async { [self] in
            let uncachedAssets = assets.filter { asset in
                let cacheKey = key(for: asset.localIdentifier, targetSize: targetSize) as NSString
                return cache.object(forKey: cacheKey) == nil
            }
            guard !uncachedAssets.isEmpty else { return }

            // Never download offscreen iCloud items while preheating.
            cachingImageManager.startCachingImages(
                for: uncachedAssets,
                targetSize: targetSize,
                contentMode: .aspectFill,
                options: Self.preheatOptions
            )
        }
    }
    
    /// Stop prefetching thumbnails
    func stopPrefetching(for assets: [PHAsset], targetSize: CGSize = ThumbnailCache.defaultTargetSize) {
        preheatQueue.async { [self] in
            cachingImageManager.stopCachingImages(
                for: assets,
                targetSize: targetSize,
                contentMode: .aspectFill,
                options: Self.preheatOptions
            )
        }
    }

    func stopAllPrefetching() {
        preheatQueue.async { [cachingImageManager] in cachingImageManager.stopCachingImagesForAllAssets() }
    }
    
    /// Clear all cached thumbnails
    func clearCache() {
        cache.removeAllObjects()
        preheatQueue.async { [cachingImageManager] in cachingImageManager.stopCachingImagesForAllAssets() }
    }
    
    /// Keep legacy callers invalidating every cached resolution of this asset.
    func removeThumbnail(for localIdentifier: String) {
        invalidateThumbnail(for: localIdentifier)
    }
}
