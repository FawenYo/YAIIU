import Foundation
import Photos

/// Links Live Photo stills to their paired videos on Immich when both halves
/// were uploaded but the link was not made at upload time: background uploads
/// whose proxy missed the pairing (restart, another replica) and stills
/// uploaded before their video. Also finds stills whose video never arrived.
actor LivePhotoLinkService {
    static let shared = LivePhotoLinkService()

    private var isRunning = false

    private init() {}

    func linkPendingPairs(serverURL: String, apiKey: String) async {
        guard !isRunning, !serverURL.isEmpty, !apiKey.isEmpty else { return }
        isRunning = true
        defer { isRunning = false }

        let pairs = DatabaseManager.shared.unlinkedLivePhotoPairs()
        guard !pairs.isEmpty else { return }

        var linked = 0
        var failed = 0
        for pair in pairs {
            do {
                try await ImmichAPIService.shared.linkLivePhoto(
                    stillId: pair.stillId,
                    videoId: pair.videoId,
                    serverURL: serverURL,
                    apiKey: apiKey
                )
                DatabaseManager.shared.recordLivePhotoLink(
                    localIdentifier: pair.localIdentifier,
                    stillId: pair.stillId,
                    videoId: pair.videoId
                )
                linked += 1
            } catch {
                failed += 1
                logDebug("Live Photo link failed for \(pair.localIdentifier): \(error.localizedDescription)", category: .sync)
            }
        }
        if failed > 0 {
            logWarning("Live Photo linking: \(linked) linked, \(failed) failed; retrying after the next sync", category: .sync)
        } else {
            logInfo("Live Photo linking: \(linked) linked", category: .sync)
        }
    }

    /// The hash that marks a Live Photo as uploaded covers only its still. A
    /// reinstall or a new login forgets that the video was still waiting, so
    /// compare with the server and queue every video it does not have.
    func queueMissingVideos() async {
        // A partial library view would clear the marks of photos it hides.
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        // A running sync may have emptied the server cache.
        await ServerAssetVerificationGate.shared.acquire()
        let changed = updateMissingVideos()
        await ServerAssetVerificationGate.shared.release()
        if changed { await MainActor.run { HashManager.shared.loadCachedStatus() } }
    }

    /// Returns whether any photo's upload status changed.
    private func updateMissingVideos() -> Bool {
        let database = DatabaseManager.shared
        guard database.getSyncMetadata()?.hasLivePhotoVideos == true else { return false }
        let startedAt = Date()
        let options = PHFetchOptions.includingAllBurstAssets()
        options.predicate = NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.photoLive.rawValue)
        var livePhotoIds: [String] = []
        PhotoLibraryEnumeration.forEach(in: PHAsset.fetchAssets(with: options)) { asset, _ in
            livePhotoIds.append(asset.localIdentifier)
        }
        guard var missing = database.livePhotosWithoutServerVideo(among: livePhotoIds) else { return false }

        let marked = database.livePhotosMarkedVideoMissing()
        // Nothing can complete a photo whose video is not on this device either.
        let added = Self.havingPairedVideo(missing.subtracting(marked))
        missing = missing.intersection(marked).union(added)
        let cleared = marked.subtracting(missing)
        if !added.isEmpty || !cleared.isEmpty {
            guard database.markLivePhotoVideosMissing(added, clearing: cleared) else { return false }
        }
        do {
            try BackgroundUploadDatabase.shared.enqueueAssets(missing, afterNewAssets: true)
        } catch {
            logError("Could not queue missing Live Photo videos: \(error.localizedDescription)", category: .sync)
        }

        let summary = "Live Photo check: livePhotos=\(livePhotoIds.count), withoutVideo=\(missing.count), "
            + "new=\(added.count), completed=\(cleared.count), elapsed=\(String(format: "%.2f", Date().timeIntervalSince(startedAt)))s"
        if added.isEmpty {
            logDebug(summary, category: .sync)
        } else {
            logInfo(summary, category: .sync)
        }
        return !added.isEmpty || !cleared.isEmpty
    }

    private static func havingPairedVideo(_ identifiers: Set<String>) -> Set<String> {
        guard !identifiers.isEmpty else { return [] }
        var result = Set<String>()
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(identifiers), options: .includingAllBurstAssets())
        PhotoLibraryEnumeration.forEach(in: assets) { asset, _ in
            if PHAssetResource.assetResources(for: asset).contains(where: {
                $0.type == .pairedVideo || $0.type == .fullSizePairedVideo
            }) {
                result.insert(asset.localIdentifier)
            }
        }
        return result
    }
}
