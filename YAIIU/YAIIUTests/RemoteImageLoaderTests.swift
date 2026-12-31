import Network
import XCTest
@testable import YAIIU

@MainActor
final class RemoteImageLoaderTests: XCTestCase {
    func testLogoutCancelsLoadInProgress() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        defer { server.cancel() }
        let ready = expectation(description: "Server is ready")
        server.stateUpdateHandler = { if $0 == .ready { ready.fulfill() } }
        // Accepts the request and never answers it.
        let requested = expectation(description: "Request arrived")
        // Everything here runs on the main queue.
        nonisolated(unsafe) var connection: NWConnection?
        server.newConnectionHandler = {
            connection = $0
            $0.start(queue: .main)
            requested.fulfill()
        }
        server.start(queue: .main)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(server.port)

        let asset = RemoteAsset(
            id: UUID(), creationDate: Date(), width: 1, height: 1, durationMilliseconds: 0,
            isVideo: false, isFavorite: false, imageVersion: 0
        )
        let ended = expectation(description: "Load ended")
        var result: Result<UIImage, Error>?
        Task {
            result = await Task {
                try await RemoteImageLoader.shared.image(
                    for: asset, size: .thumbnail,
                    connection: RemoteConnection(serverURL: "http://127.0.0.1:\(port)", accessToken: "token")
                )
            }.result
            ended.fulfill()
        }
        await fulfillment(of: [requested], timeout: 5)
        XCTAssertNil(result)

        RemoteImageLoader.shared.removeAll()

        await fulfillment(of: [ended], timeout: 5)
        XCTAssertThrowsError(try XCTUnwrap(result).get())
        connection?.cancel()
    }

    /// The server's address differs between the home network and elsewhere.
    func testSavedThumbnailNeedsNoServer() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 4), format: format)
            .jpegData(withCompressionQuality: 1) { $0.fill(CGRect(x: 0, y: 0, width: 8, height: 4)) }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        defer { server.cancel() }
        let ready = expectation(description: "Server is ready")
        server.stateUpdateHandler = { if $0 == .ready { ready.fulfill() } }
        server.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                // Expired on arrival: the picture of a version never changes.
                let head = "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nCache-Control: private, max-age=0\r\n"
                    + "Content-Length: \(picture.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + picture, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        server.start(queue: .main)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(server.port)
        func asset(_ id: UUID, version: Int64) -> RemoteAsset {
            RemoteAsset(
                id: id, creationDate: Date(), width: 8, height: 4, durationMilliseconds: 0,
                isVideo: false, isFavorite: false, imageVersion: version
            )
        }
        let photo = asset(UUID(), version: 1)
        let loader = RemoteImageLoader.shared
        let beforeDownload = await loader.savedThumbnail(for: photo)
        XCTAssertNil(beforeDownload)

        _ = try await loader.image(
            for: photo, size: .thumbnail,
            connection: RemoteConnection(serverURL: "http://127.0.0.1:\(port)", accessToken: "token")
        )
        // Leaves only the file, as after a launch.
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertNil(loader.cachedThumbnail(for: photo))

        let saved = await loader.savedThumbnail(for: photo)
        XCTAssertEqual(saved?.size, CGSize(width: 8, height: 4))
        let afterEdit = await loader.savedThumbnail(for: asset(photo.id, version: 2))
        XCTAssertNil(afterEdit)
        loader.removeAll()
        // URLCache empties itself in the background.
        var afterLogout = await loader.savedThumbnail(for: photo)
        for _ in 0..<50 where afterLogout != nil {
            try await Task.sleep(for: .milliseconds(100))
            afterLogout = await loader.savedThumbnail(for: photo)
        }
        XCTAssertNil(afterLogout)
    }

    /// Only a redirect to the same server may receive the login.
    func testSameOriginIgnoresSpellingButNotTheServer() throws {
        func isSameOrigin(_ first: String, _ second: String) throws -> Bool {
            RemoteImageLoader.isSameOrigin(try XCTUnwrap(URL(string: first)), try XCTUnwrap(URL(string: second)))
        }
        XCTAssertTrue(try isSameOrigin("Https://Photos.Example.com/a", "https://photos.example.com/b"))
        XCTAssertTrue(try isSameOrigin("https://photos.example.com:443/a", "https://photos.example.com/b"))
        XCTAssertTrue(try isSameOrigin("http://photos.example.com/a", "http://photos.example.com:80/b"))

        XCTAssertFalse(try isSameOrigin("https://photos.example.com/a", "https://example.com/a"))
        XCTAssertFalse(try isSameOrigin("https://photos.example.com/a", "http://photos.example.com/a"))
        XCTAssertFalse(try isSameOrigin("https://photos.example.com/a", "http://photos.example.com:443/a"))
        XCTAssertFalse(try isSameOrigin("http://photos.example.com:2283/a", "http://photos.example.com:3000/a"))
    }
}
