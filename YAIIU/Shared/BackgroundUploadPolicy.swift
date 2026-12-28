import Foundation

/// Network state used to decide whether the extension may create new upload jobs.
public enum BackgroundUploadNetworkInterface: Equatable {
    case wifi
    case cellular
    case other
    case unavailable
    case unknown
}

public enum BackgroundUploadPolicy {
    /// Existing retry and acknowledgement jobs are not subject to this policy.
    public static func canCreateNewJobs(
        allowCellular: Bool,
        interface: BackgroundUploadNetworkInterface
    ) -> Bool {
        switch interface {
        case .wifi:
            return true
        case .cellular:
            return allowCellular
        case .other, .unavailable, .unknown:
            return false
        }
    }
    public enum RequestPurpose {
        case newJob
        case retry
    }

    public static func allowsCellularAccess(
        for purpose: RequestPurpose,
        allowCellular: Bool
    ) -> Bool {
        switch purpose {
        case .newJob:
            return allowCellular
        case .retry:
            return true
        }
    }
    /// Bound diagnostic retries and keep all copies of a selected asset together.
    public static func isolationGroups<Item, AssetID: Hashable>(
        _ jobs: [Item],
        maxGroups: Int,
        assetIdentifier: (Item) -> AssetID
    ) -> [[Item]] {
        guard maxGroups > 0 else { return [] }
        var groups = [[Item]]()
        var indices = [AssetID: Int]()
        for job in jobs {
            let identifier = assetIdentifier(job)
            if let index = indices[identifier] {
                groups[index].append(job)
            } else if groups.count < maxGroups {
                indices[identifier] = groups.count
                groups.append([job])
            }
        }
        return groups
    }

}

/// iOS cuts a header value off at its first non-ASCII character, so filenames
/// travel percent-encoded and immich-proxy decodes them.
enum UploadFilenameHeader {
    static let encodingField = "X-Filename-Encoding"
    static let encoding = "percent"

    // Plain ASCII names stay readable for proxies that do not decode yet.
    private static let unescapedCharacters = CharacterSet(charactersIn: " "..."~")
        .subtracting(CharacterSet(charactersIn: "%"))

    static func encode(_ filename: String) -> String {
        filename.addingPercentEncoding(withAllowedCharacters: unescapedCharacters) ?? filename
    }

    static func decode(_ value: String) -> String {
        value.removingPercentEncoding ?? value
    }
}

/// Limits public-API state recovery across extension process lifetimes.
final class BackgroundUploadCreationRecovery {
    private let preferences: UserDefaults?
    private let attemptedKey = "yaiiu_background_upload_creation_recovery_attempted"

    init(preferences: UserDefaults?) {
        self.preferences = preferences
    }

    /// A creation failure can mean PhotoKit is still finishing its previous pass.
    /// Permit one yield to the system, not an unlimited retry loop for bad resources.
    func requestRetry(after error: NSError) -> Bool {
        guard error.domain == "PHPhotosErrorDomain", error.code == -1,
              let preferences, !preferences.bool(forKey: attemptedKey) else {
            return false
        }
        preferences.set(true, forKey: attemptedKey)
        return true
    }

    func recordSuccessfulCreation() {
        preferences?.removeObject(forKey: attemptedKey)
    }
}
