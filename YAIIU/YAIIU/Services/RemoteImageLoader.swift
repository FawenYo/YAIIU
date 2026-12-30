import AVFoundation
import ImageIO
import UIKit

/// The server and login used to load photos from the server.
struct RemoteConnection {
    let serverURL: String
    let accessToken: String
}

extension SettingsManager {
    /// Read for every request: the address changes with the Wi-Fi network.
    var remoteConnection: RemoteConnection {
        RemoteConnection(serverURL: activeServerURL, accessToken: apiKey)
    }
}

/// Loads the server's rendered images. Decoded thumbnails stay in memory and
/// downloaded files on disk until logout.
@MainActor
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

    private let thumbnails = NSCache<NSString, UIImage>()
    private let urlCache = URLCache(
        memoryCapacity: 0,
        diskCapacity: 512 * 1024 * 1024,
        directory: URL.cachesDirectory.appending(path: "RemoteImages")
    )
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.default
        // Loads store their files themselves: URLSession can still store a response
        // after returning it, when a logout has already emptied the cache.
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()
    /// Loads of the current login. The session itself is never invalidated at
    /// logout: starting a request on an invalidated session crashes the app.
    private var loads: Set<Task<CGImage, Error>> = []

    override private init() {
        super.init()
        thumbnails.totalCostLimit = 64 * 1024 * 1024
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(removeThumbnails),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
    }

    @objc private func removeThumbnails() {
        thumbnails.removeAllObjects()
    }

    func cachedThumbnail(for asset: RemoteAsset) -> UIImage? {
        thumbnails.object(forKey: Self.thumbnailKey(asset))
    }

    func image(for asset: RemoteAsset, size: Size, connection: RemoteConnection) async throws -> UIImage {
        var request = URLRequest(url: try Self.imageURL(for: asset, size: size, serverURL: connection.serverURL))
        request.setValue("Bearer \(connection.accessToken)", forHTTPHeaderField: "Authorization")

        // Detached because decoding must never run on the main actor.
        let load = Task.detached(priority: .userInitiated) { [session, urlCache, request] in
            if let cached = urlCache.cachedResponse(for: request),
               let image = Self.decode(cached.data, maxPixelSize: size.maxPixelSize) {
                return image
            }
            let (data, response) = try await session.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode else { throw ImmichAPIError.invalidResponse }
            guard status == 200 else { throw ImmichAPIError.serverError(statusCode: status, message: "") }
            try Task.checkCancellation()
            guard let image = Self.decode(data, maxPixelSize: size.maxPixelSize) else {
                throw ImmichAPIError.invalidResponse
            }
            urlCache.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
            return image
        }
        loads.insert(load)
        defer { loads.remove(load) }
        let decoded = try await withTaskCancellationHandler { try await load.value } onCancel: { load.cancel() }
        // A logout drops all loads and empties the cache.
        guard loads.contains(load) else { throw CancellationError() }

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
        guard let url = URL(string: "\(connection.serverURL)/api/assets/\(asset.serverId)/video/playback"),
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
        let ended = loads
        loads.removeAll()
        ended.forEach { $0.cancel() }
        thumbnails.removeAllObjects()
        urlCache.removeAllCachedResponses()
        Task {
            // A load that was just finishing can still store its file.
            for load in ended { _ = await load.result }
            urlCache.removeAllCachedResponses()
        }
    }

    // MARK: - URLSessionTaskDelegate

    /// URLSession drops the login when it follows a redirect, which the server
    /// uses to send a full-size request to the original file.
    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var request = request
        if let original = task.originalRequest, let from = original.url, let to = request.url,
           Self.isSameOrigin(from, to) {
            request.setValue(original.value(forHTTPHeaderField: "Authorization"), forHTTPHeaderField: "Authorization")
        }
        completionHandler(request)
    }

    /// The original address is as the user typed it, while URLSession writes the
    /// redirected one in lowercase.
    nonisolated static func isSameOrigin(_ first: URL, _ second: URL) -> Bool {
        func origin(_ url: URL) -> (String?, String?, Int) {
            let scheme = url.scheme?.lowercased()
            return (scheme, url.host()?.lowercased(), url.port ?? (scheme == "https" ? 443 : 80))
        }
        return origin(first) == origin(second)
    }

    // MARK: - Helpers

    private static func thumbnailKey(_ asset: RemoteAsset) -> NSString {
        "\(asset.serverId)_\(asset.imageVersion)" as NSString
    }

    /// The version makes the address change with the picture, so an edited photo
    /// is never answered from the disk cache.
    private static func imageURL(for asset: RemoteAsset, size: Size, serverURL: String) throws -> URL {
        guard var components = URLComponents(string: "\(serverURL)/api/assets/\(asset.serverId)/thumbnail") else {
            throw ImmichAPIError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "size", value: size.rawValue),
            URLQueryItem(name: "c", value: String(asset.imageVersion))
        ]
        guard let url = components.url else { throw ImmichAPIError.invalidURL }
        return url
    }

    nonisolated private static func decode(_ data: Data, maxPixelSize: Int) -> CGImage? {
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
