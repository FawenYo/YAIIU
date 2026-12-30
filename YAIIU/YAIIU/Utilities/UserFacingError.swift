import Foundation

/// Turns transport and server failures into text that says what to do next.
/// Raw descriptions, which can contain server JSON, belong in the logs only.
enum UserFacingError {
    enum Context {
        case login
        case upload
        case browse
    }

    static func message(for error: Error, context: Context) -> String {
        if let apiError = error as? ImmichAPIError {
            switch apiError {
            case .invalidURL:
                return L10n.Errors.invalidAddress
            case .invalidResponse:
                return L10n.Errors.notImmich
            case .serverError(let statusCode, _):
                return message(forStatusCode: statusCode, context: context)
            case .uploadFailed:
                return L10n.UploadStatus.failed
            }
        }
        if error is DecodingError { return L10n.Errors.notImmich }
        if let urlError = error as? URLError { return message(for: urlError) }
        return error.localizedDescription
    }

    private static func message(forStatusCode statusCode: Int, context: Context) -> String {
        switch (statusCode, context) {
        case (400, .login), (401, .login):
            return L10n.Errors.credentials
        case (401, _):
            return L10n.Errors.sessionExpired
        case (404, .login), (405, .login):
            return L10n.Errors.notImmich
        case (413, _):
            return L10n.Errors.fileTooLarge
        default:
            return L10n.Errors.server(statusCode)
        }
    }

    private static func message(for error: URLError) -> String {
        switch error.code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return L10n.Errors.offline
        case .cannotFindHost, .dnsLookupFailed:
            return L10n.Errors.hostNotFound
        case .badURL, .unsupportedURL:
            return L10n.Errors.invalidAddress
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return L10n.Errors.certificate
        default:
            return L10n.Errors.unreachable
        }
    }
}
