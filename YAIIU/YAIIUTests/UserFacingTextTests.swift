import XCTest
@testable import YAIIU

final class ServerAddressTests: XCTestCase {
    func testPublicHostDefaultsToHTTPS() {
        XCTAssertEqual(ServerAddress.normalized(" photos.example.com/ "), "https://photos.example.com")
        XCTAssertEqual(ServerAddress.normalized("example.com/immich//"), "https://example.com/immich")
        XCTAssertEqual(ServerAddress.normalized("photos.example.com:2283"), "https://photos.example.com:2283")
    }

    func testLocalAddressesDefaultToHTTP() {
        XCTAssertEqual(ServerAddress.normalized("192.168.1.5"), "http://192.168.1.5")
        XCTAssertEqual(ServerAddress.normalized("nas"), "http://nas")
        XCTAssertEqual(ServerAddress.normalized("immich.LOCAL"), "http://immich.LOCAL")
        XCTAssertEqual(ServerAddress.normalized("192.168.1.5:2283"), "http://192.168.1.5:2283")
        XCTAssertEqual(ServerAddress.normalized("nas:2283"), "http://nas:2283")
        XCTAssertEqual(ServerAddress.normalized("[fd00::1]"), "http://[fd00::1]")
        XCTAssertEqual(ServerAddress.normalized("[fd00::1]:2283"), "http://[fd00::1]:2283")
    }

    func testTypedSchemeIsKept() {
        XCTAssertEqual(ServerAddress.normalized("http://photos.example.com"), "http://photos.example.com")
        XCTAssertEqual(ServerAddress.normalized("HTTPS://192.168.1.5/"), "HTTPS://192.168.1.5")
        XCTAssertEqual(ServerAddress.normalized(" / "), "")
    }
}

final class UserFacingErrorTests: XCTestCase {
    private let serverJSON = #"{"message":"Incorrect email or password","correlationId":"3xk9q"}"#

    func testRejectedPasswordDiffersFromExpiredSession() {
        let error = ImmichAPIError.serverError(statusCode: 401, message: serverJSON)
        XCTAssertEqual(UserFacingError.message(for: error, context: .login), L10n.Errors.credentials)
        XCTAssertEqual(UserFacingError.message(for: error, context: .upload), L10n.Errors.sessionExpired)
    }

    func testServerPayloadNeverReachesTheUser() {
        for code in [400, 403, 404, 413, 500, 502] {
            let error = ImmichAPIError.serverError(statusCode: code, message: serverJSON)
            for context in [UserFacingError.Context.login, .upload] {
                XCTAssertFalse(UserFacingError.message(for: error, context: context).contains("{"), "\(code)")
            }
        }
    }

    func testTransportErrorsBridgedFromNSErrorAreClassified() {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertEqual(UserFacingError.message(for: offline, context: .upload), L10n.Errors.offline)
        XCTAssertEqual(
            UserFacingError.message(for: URLError(.cannotFindHost), context: .login), L10n.Errors.hostNotFound
        )
    }
}
