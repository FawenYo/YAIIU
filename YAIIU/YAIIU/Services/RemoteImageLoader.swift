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
    /// Apart from the larger pictures, which would push them out of a shared cache.
    private let thumbnailFiles = RemoteImageLoader.fileCache("RemoteThumbnails")
    private let pictureFiles = RemoteImageLoader.fileCache("RemoteImages")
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
    private var downloads: Set<Task<URL, Error>> = []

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

    /// A thumbnail downloaded before; nil when it has to come from the server.
    func savedThumbnail(for asset: RemoteAsset) async -> UIImage? {
        try? await load(asset, size: .thumbnail, request: nil)
    }

    func image(for asset: RemoteAsset, size: Size, connection: RemoteConnection) async throws -> UIImage {
        var request = URLRequest(url: try Self.imageURL(for: asset, size: size, serverURL: connection.serverURL))
        request.setValue("Bearer \(connection.accessToken)", forHTTPHeaderField: "Authorization")
        return try await load(asset, size: size, request: request)
    }

    /// Without a request only a file saved on this device is used.
    private func load(_ asset: RemoteAsset, size: Size, request: URLRequest?) async throws -> UIImage {
        let files = size == .thumbnail ? thumbnailFiles : pictureFiles
        let file = Self.fileKey(for: asset, size: size)
        // Detached because decoding must never run on the main actor.
        let load = Task.detached(priority: .userInitiated) { [session] in
            try Task.checkCancellation()
            if let saved = files.cachedResponse(for: file),
               let image = Self.decode(saved.data, maxPixelSize: size.maxPixelSize) {
                return image
            }
            guard let request else { throw URLError(.cannotLoadFromNetwork) }
            let (data, response) = try await session.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode else { throw ImmichAPIError.invalidResponse }
            guard status == 200 else { throw ImmichAPIError.serverError(statusCode: status, message: "") }
            try Task.checkCancellation()
            guard let image = Self.decode(data, maxPixelSize: size.maxPixelSize) else {
                throw ImmichAPIError.invalidResponse
            }
            files.storeCachedResponse(CachedURLResponse(response: response, data: data), for: file)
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

    /// Downloads a file as it was uploaded. The caller deletes it.
    func downloadOriginal(
        of serverId: String, fileExtension: String, connection: RemoteConnection
    ) async throws -> URL {
        guard let url = URL(string: "\(connection.serverURL)/api/assets/\(serverId)/original") else {
            throw ImmichAPIError.invalidURL
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(connection.accessToken)", forHTTPHeaderField: "Authorization")
        let download = Task.detached(priority: .userInitiated) { [session, request] in
            let (downloaded, response) = try await session.download(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                try? FileManager.default.removeItem(at: downloaded)
                throw ImmichAPIError.serverError(statusCode: status, message: "")
            }
            let file = URL.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension(fileExtension)
            try FileManager.default.moveItem(at: downloaded, to: file)
            return file
        }
        downloads.insert(download)
        defer { downloads.remove(download) }
        return try await download.value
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
        downloads.forEach { $0.cancel() }
        thumbnails.removeAllObjects()
        removeFiles()
        Task {
            // A load that was just finishing can still store its file.
            for load in ended { _ = await load.result }
            removeFiles()
        }
    }

    private func removeFiles() {
        thumbnailFiles.removeAllCachedResponses()
        pictureFiles.removeAllCachedResponses()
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

    private static func fileCache(_ directory: String) -> URLCache {
        URLCache(
            memoryCapacity: 0,
            diskCapacity: 256 * 1024 * 1024,
            directory: URL.cachesDirectory.appending(path: directory)
        )
    }

    /// Leaves out the server's address, which changes with the Wi-Fi network. The
    /// version changes with the picture, so an edited photo is loaded again.
    private static func fileKey(for asset: RemoteAsset, size: Size) -> URLRequest {
        URLRequest(url: URL(
            string: "https://immich.invalid/\(asset.serverId)/\(size.rawValue)?c=\(asset.imageVersion)"
        )!)
    }

    /// The version keeps caches between the app and the server from answering
    /// with the picture from before an edit.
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
