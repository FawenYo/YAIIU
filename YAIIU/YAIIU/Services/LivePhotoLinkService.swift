import Foundation

/// Links Live Photo stills to their paired videos on Immich when both halves
/// were uploaded but the link was not made at upload time: background uploads
/// whose proxy missed the pairing (restart, another replica) and stills
/// uploaded before their video.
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
}
