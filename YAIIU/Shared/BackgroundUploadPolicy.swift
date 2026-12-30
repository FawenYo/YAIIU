import Foundation

/// Network state used to decide whether the extension may create new upload jobs.
public enum BackgroundUploadNetworkInterface: Equatable {
    case wifi
    case cellular
    case other
    case unavailable
    case unknown
}

/// Which copies of each asset the server has, as far as the app has verified.
struct ServerCopies {
    /// The still or video, and any RAW.
    var complete = Set<String>()
    var primaryOnly = Set<String>()
    var rawOnly = Set<String>()
    /// Live Photos whose still is on the server without its video.
    var livePhotosWithoutVideo = Set<String>()

    /// The app verifies only a Live Photo's still. Its video counts as uploaded
    /// unless the app found it missing, or this device uploaded a part of the
    /// photo, whose video is then a separate job that may still fail.
    func isSettled(_ assetId: String, isLivePhoto: Bool, hasUploadReceipt: @autoclosure () -> Bool) -> Bool {
        complete.contains(assetId)
            && (!isLivePhoto || hasLivePhotoVideo(assetId, hasUploadReceipt: hasUploadReceipt()))
    }

    func contains(
        _ resourceType: String, of assetId: String, isLivePhoto: Bool, hasUploadReceipt: @autoclosure () -> Bool
    ) -> Bool {
        if resourceType == "raw" { return complete.contains(assetId) || rawOnly.contains(assetId) }
        guard complete.contains(assetId) || primaryOnly.contains(assetId) else { return false }
        return resourceType != "video" || !isLivePhoto
            || hasLivePhotoVideo(assetId, hasUploadReceipt: hasUploadReceipt())
    }

    private func hasLivePhotoVideo(_ assetId: String, hasUploadReceipt: @autoclosure () -> Bool) -> Bool {
        !livePhotosWithoutVideo.contains(assetId) && !hasUploadReceipt()
    }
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

/// Holds back new background uploads after a login until the app has compared
/// the library with the server. Before that, the extension cannot tell which
/// photos the server already has and uploads them again.
final class InitialServerMatch {
    /// The comparison needs the app in the foreground, which may not happen
    /// again, so after this long backing up matters more than repeated uploads.
    static let waitLimit: TimeInterval = 24 * 60 * 60

    private let preferences: UserDefaults?
    private let requiredSinceKey = "yaiiu_server_match_required_since"

    init(preferences: UserDefaults?) {
        self.preferences = preferences
    }

    /// Login whose library is not compared with the server yet.
    var requiredSince: Date? {
        preferences?.object(forKey: requiredSinceKey) as? Date
    }

    func require(at date: Date = Date()) {
        preferences?.set(date, forKey: requiredSinceKey)
    }

    /// `startedAt` is when the finished comparison began; server state cleared
    /// after that needs another one.
    func complete(startedAt: Date) {
        guard let requiredSince, requiredSince <= startedAt else { return }
        preferences?.removeObject(forKey: requiredSinceKey)
    }

    func blocksNewUploads(at date: Date = Date()) -> Bool {
        guard let requiredSince else { return false }
        // A clock set back must not extend the wait.
        return (0..<Self.waitLimit).contains(date.timeIntervalSince(requiredSince))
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
