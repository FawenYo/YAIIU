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
            id: UUID().uuidString, isImage: true, isFavorite: false, ratio: 1, thumbhash: nil,
            durationMilliseconds: nil, fileCreatedAt: "2026-12-01T00:00:00", localOffsetHours: 0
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
