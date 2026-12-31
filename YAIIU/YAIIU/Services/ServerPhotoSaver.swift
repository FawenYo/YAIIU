import CoreLocation
import Photos

/// Saves photos that are only on the server to the photo library of this device.
/// The library change then has them compared with the server like any new photo.
@MainActor
final class ServerPhotoSaver: ObservableObject {
    static let shared = ServerPhotoSaver()

    /// Server photos that are being saved.
    @Published private(set) var running: Set<UUID> = []

    private init() {}

    /// Returns the local identifier of the new photo.
    func save(_ asset: RemoteAsset, connection: RemoteConnection) async throws -> String {
        running.insert(asset.id)
        defer { running.remove(asset.id) }

        let details = try await ImmichAPIService.shared.fetchAssetDetails(
            assetId: asset.serverId, serverURL: connection.serverURL, apiKey: connection.accessToken
        )
        let original = try await RemoteImageLoader.shared.downloadOriginal(
            of: asset.serverId, fileExtension: (details.originalFileName as NSString).pathExtension,
            connection: connection
        )
        defer { try? FileManager.default.removeItem(at: original) }

        if let videoId = details.livePhotoVideoId {
            let video = try await RemoteImageLoader.shared.downloadOriginal(
                of: videoId, fileExtension: "mov", connection: connection
            )
            defer { try? FileManager.default.removeItem(at: video) }
            do {
                return try await Self.create(asset, details: details, original: original, pairedVideo: video)
            } catch {
                // Other phones write videos that iOS does not accept as a Live Photo.
                logWarning("Live Photo is saved as a still: \(error.localizedDescription)", category: .app)
            }
        }
        return try await Self.create(asset, details: details, original: original, pairedVideo: nil)
    }

    nonisolated private static func create(
        _ asset: RemoteAsset, details: RemoteAssetDetails, original: URL, pairedVideo: URL?
    ) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            var identifier: String?
            try PHPhotoLibrary.shared().performChangesAndWait {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = details.originalFileName
                // A long video would otherwise need its size twice. A Live Photo
                // keeps the file for a second attempt.
                options.shouldMoveFile = pairedVideo == nil
                request.addResource(with: asset.isVideo ? .video : .photo, fileURL: original, options: options)
                if let pairedVideo {
                    request.addResource(with: .pairedVideo, fileURL: pairedVideo, options: nil)
                }
                request.creationDate = asset.creationDate
                request.isFavorite = asset.isFavorite
                if let latitude = details.exifInfo?.latitude, let longitude = details.exifInfo?.longitude {
                    request.location = CLLocation(latitude: latitude, longitude: longitude)
                }
                identifier = request.placeholderForCreatedAsset?.localIdentifier
            }
            guard let identifier else { throw PHPhotosError(.internalError) }
            logInfo("Server photo saved to this device: \(asset.serverId)", category: .app)
            return identifier
        }.value
    }
}
