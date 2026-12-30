import AVFoundation
import ImageIO
import UIKit

/// Loads the server's rendered images. Decoded thumbnails stay in memory, and
/// URLSession keeps the downloaded files on disk as long as the server allows.
final class RemoteImageLoader: NSObject, URLSessionTaskDelegate {
    static let shared = RemoteImageLoader()

    /// Sizes rendered by the server.
    enum Size: String {
        case thumbnail
        case preview
        /// The server answers with the preview when it has nothing larger to show.
        case fullsize

        /// Longest decoded side; the server's full-size files have no limit.
        fileprivate var maxPixelSize: Int {
            switch self {
            case .thumbnail: 512
            case .preview: 2880
            case .fullsize: 4096
            }
        }
    }

    /// NSCache is thread-safe but not marked Sendable.
    nonisolated(unsafe) private let thumbnails = NSCache<NSString, UIImage>()
    private let urlCache = URLCache(
        memoryCapacity: 0,
        diskCapacity: 512 * 1024 * 1024,
        directory: URL.cachesDirectory.appending(path: "RemoteImages")
    )
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = urlCache
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    override private init() {
        super.init()
        thumbnails.totalCostLimit = 64 * 1024 * 1024
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { [thumbnails] _ in thumbnails.removeAllObjects() }
    }

    func cachedThumbnail(for asset: RemoteAsset) -> UIImage? {
        thumbnails.object(forKey: Self.thumbnailKey(asset))
    }

    func image(for asset: RemoteAsset, size: Size, connection: RemoteConnection) async throws -> UIImage {
        var request = URLRequest(url: try Self.imageURL(for: asset, size: size, serverURL: connection.serverURL))
        request.setValue("Bearer \(connection.accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw ImmichAPIError.invalidResponse }
        guard status == 200 else { throw ImmichAPIError.serverError(statusCode: status, message: "") }
        try Task.checkCancellation()

        // Decoding must never run on the caller's main actor.
        let decoded = await Task.detached(priority: .userInitiated) {
            Self.decode(data, maxPixelSize: size.maxPixelSize)
        }.value
        guard let decoded else { throw ImmichAPIError.invalidResponse }

        if size == .thumbnail {
            thumbnails.setObject(
                UIImage(cgImage: decoded), forKey: Self.thumbnailKey(asset), cost: decoded.bytesPerRow * decoded.height
            )
        }
        return UIImage(cgImage: decoded)
    }

    /// Streams with a cookie because AVFoundation has no public option for an
    /// Authorization header. The server accepts the login in either form.
    func videoAsset(for asset: RemoteAsset, connection: RemoteConnection) -> AVURLAsset? {
        guard let url = URL(string: "\(connection.serverURL)/api/assets/\(asset.id)/video/playback"),
              let host = url.host(),
              let cookie = HTTPCookie(properties: [
                  .name: "immich_access_token",
                  .value: connection.accessToken,
                  .domain: host,
                  .path: "/"
              ]) else { return nil }
        return AVURLAsset(url: url, options: [AVURLAssetHTTPCookiesKey: [cookie]])
    }

    /// Private photos of the account must not outlive its login.
    func removeAll() {
        thumbnails.removeAllObjects()
        urlCache.removeAllCachedResponses()
    }

    // MARK: - URLSessionTaskDelegate

    /// URLSession drops the login when it follows a redirect, which the server
    /// uses to send a full-size request to the original file.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var request = request
        if let original = task.originalRequest,
           request.url?.host() == original.url?.host(),
           request.url?.port == original.url?.port,
           request.url?.scheme == original.url?.scheme {
            request.setValue(original.value(forHTTPHeaderField: "Authorization"), forHTTPHeaderField: "Authorization")
        }
        completionHandler(request)
    }

    // MARK: - Helpers

    private static func thumbnailKey(_ asset: RemoteAsset) -> NSString {
        "\(asset.id)_\(asset.thumbhash ?? "")" as NSString
    }

    /// The thumbhash makes the address change with the picture, so an edited photo
    /// is never answered from the disk cache.
    private static func imageURL(for asset: RemoteAsset, size: Size, serverURL: String) throws -> URL {
        guard var components = URLComponents(string: "\(serverURL)/api/assets/\(asset.id)/thumbnail") else {
            throw ImmichAPIError.invalidURL
        }
        components.queryItems = [URLQueryItem(name: "size", value: size.rawValue)]
        if let thumbhash = asset.thumbhash {
            components.queryItems?.append(URLQueryItem(name: "c", value: thumbhash))
        }
        guard let url = components.url else { throw ImmichAPIError.invalidURL }
        return url
    }

    private static func decode(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
        ) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary)
    }
}
