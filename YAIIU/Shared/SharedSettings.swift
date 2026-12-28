import CryptoKit
import Foundation
import Security

/// SharedSettings uses App Group to share settings between the main App and Extension
/// App Group: group.com.fawenyo.yaiiu

class SharedSettings {
    static let shared = SharedSettings()
    
    private let appGroupIdentifier = "group.com.fawenyo.yaiiu"
    private let userDefaults: UserDefaults?
    let initialServerMatch: InitialServerMatch
    
    // MARK: - Keys
    private let serverURLKey = "immich_server_url"
    private let internalServerURLKey = "immich_internal_server_url"
    private let internalNetworkSSIDKey = "immich_internal_network_ssid"
    private let isLoggedInKey = "immich_is_logged_in"
    private let backgroundUploadEnabledKey = "immich_background_upload_enabled"
    private let allowCellularBackgroundUploadKey = "immich_allow_cellular_background_upload"
    private let lastProcessedChangeTokenKey = "immich_last_processed_change_token"
    private let uploadedAssetIdentifiersKey = "immich_uploaded_asset_identifiers"
    private let lastAppVersionKey = "yaiiu_last_app_version"
    private let cloudIdSyncCompletedKey = "yaiiu_cloud_id_sync_completed"
    private let adjustmentTimeBackfillCompletedKey = "yaiiu_adjustment_time_backfill_completed"
    private let lastBackgroundUploadAtKey = "yaiiu_last_background_upload_at"
    private let logLevelKey = "yaiiu_log_level"
    
    // MARK: - Keychain
    private let keychainService = "com.fawenyo.yaiiu.shared"
    private let keychainAccount = "api_key"
    private let keychainAccessGroup = "group.com.fawenyo.yaiiu"
    
    private init() {
        userDefaults = UserDefaults(suiteName: appGroupIdentifier)
        initialServerMatch = InitialServerMatch(preferences: userDefaults)
        if userDefaults == nil {
            print("[SharedSettings] Warning: Failed to initialize UserDefaults with app group: \(appGroupIdentifier)")
        }
    }
    
    // MARK: - Server Settings
    
    var serverURL: String {
        get {
            return userDefaults?.string(forKey: serverURLKey) ?? ""
        }
        set {
            userDefaults?.set(newValue, forKey: serverURLKey)
        }
    }
    
    /// Internal server URL for local network access (optional)
    var internalServerURL: String {
        get {
            return userDefaults?.string(forKey: internalServerURLKey) ?? ""
        }
        set {
            userDefaults?.set(newValue, forKey: internalServerURLKey)
        }
    }
    
    /// WiFi SSID for internal network detection
    var internalNetworkSSID: String {
        get {
            return userDefaults?.string(forKey: internalNetworkSSIDKey) ?? ""
        }
        set {
            userDefaults?.set(newValue, forKey: internalNetworkSSIDKey)
        }
    }
    
    var apiKey: String {
        get {
            return loadAPIKeyFromKeychain() ?? ""
        }
        set {
            let status = newValue.isEmpty
                ? deleteAPIKeyFromKeychain()
                : saveAPIKeyToKeychain(newValue)
            if status != errSecSuccess && status != errSecItemNotFound {
                print("[SharedSettings] Failed to update API key in Keychain: \(status)")
            }
        }
    }
    
    var isLoggedIn: Bool {
        get {
            return userDefaults?.bool(forKey: isLoggedInKey) ?? false
        }
        set {
            userDefaults?.set(newValue, forKey: isLoggedInKey)
        }
    }
    
    // MARK: - Background Upload Settings

    var backgroundUploadURL: URL? {
        guard !serverURL.isEmpty else { return nil }
        return URL(string: "\(serverURL)/api/assets/background")
    }

    /// Identifies the server and login that uploads go to. nil while logged out.
    var uploadDestinationIdentity: String? {
        let apiKey = apiKey
        guard let url = backgroundUploadURL, !apiKey.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data("\(url.absoluteString)\u{0}\(apiKey)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    var backgroundUploadEnabled: Bool {
        get {
            return userDefaults?.bool(forKey: backgroundUploadEnabledKey) ?? false
        }
        set {
            userDefaults?.set(newValue, forKey: backgroundUploadEnabledKey)
        }
    }

    var allowCellularBackgroundUpload: Bool {
        get {
            return userDefaults?.object(forKey: allowCellularBackgroundUploadKey) as? Bool ?? true
        }
        set {
            userDefaults?.set(newValue, forKey: allowCellularBackgroundUploadKey)
        }
    }
    
    /// Timestamp of the most recent successful background upload, set by BackgroundUploadExtension.
    var lastBackgroundUploadAt: Date? {
        get {
            let timestamp = userDefaults?.double(forKey: lastBackgroundUploadAtKey) ?? 0
            return timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil
        }
        set {
            userDefaults?.set(newValue?.timeIntervalSince1970, forKey: lastBackgroundUploadAtKey)
        }
    }

    /// Minimum level recorded by both the app and the background upload extension.
    var logLevel: LogLevel {
        get {
            userDefaults?.string(forKey: logLevelKey).flatMap(LogLevel.init(rawValue:)) ?? .info
        }
        set {
            userDefaults?.set(newValue.rawValue, forKey: logLevelKey)
        }
    }

    // MARK: - Change Token to track photo library changes
    
    var lastProcessedChangeToken: Data? {
        get {
            return userDefaults?.data(forKey: lastProcessedChangeTokenKey)
        }
        set {
            userDefaults?.set(newValue, forKey: lastProcessedChangeTokenKey)
        }
    }
    
    // MARK: - Uploaded Asset Tracking
    
    var uploadedAssetIdentifiers: Set<String> {
        get {
            if let array = userDefaults?.array(forKey: uploadedAssetIdentifiersKey) as? [String] {
                return Set(array)
            }
            return []
        }
        set {
            userDefaults?.set(Array(newValue), forKey: uploadedAssetIdentifiersKey)
        }
    }
    
    func markAssetAsUploaded(_ identifier: String) {
        var identifiers = uploadedAssetIdentifiers
        identifiers.insert(identifier)
        uploadedAssetIdentifiers = identifiers
    }
    
    func isAssetUploaded(_ identifier: String) -> Bool {
        return uploadedAssetIdentifiers.contains(identifier)
    }
    
    // MARK: - Version Tracking
    
    /// Last app version that was run (e.g., "0.0.3")
    var lastAppVersion: String? {
        get {
            return userDefaults?.string(forKey: lastAppVersionKey)
        }
        set {
            userDefaults?.set(newValue, forKey: lastAppVersionKey)
        }
    }
    
    /// Whether iCloud ID sync has been completed for existing assets
    var cloudIdSyncCompleted: Bool {
        get {
            return userDefaults?.bool(forKey: cloudIdSyncCompletedKey) ?? false
        }
        set {
            userDefaults?.set(newValue, forKey: cloudIdSyncCompletedKey)
        }
    }

    /// Whether uploads made before mobile-app metadata carried adjustmentTime
    /// have had their hash-proven PhotoKit tuple published.
    var adjustmentTimeBackfillCompleted: Bool {
        get {
            return userDefaults?.bool(forKey: adjustmentTimeBackfillCompletedKey) ?? false
        }
        set {
            userDefaults?.set(newValue, forKey: adjustmentTimeBackfillCompletedKey)
        }
    }
    
    // MARK: - Sync Settings from Main App

    func syncFromMainApp(serverURL: String, apiKey: String, isLoggedIn: Bool, internalServerURL: String? = nil, ssid: String? = nil, allowCellular: Bool? = nil) {
        self.serverURL = serverURL
        self.internalServerURL = internalServerURL ?? ""
        self.internalNetworkSSID = ssid ?? ""
        self.apiKey = apiKey
        self.isLoggedIn = isLoggedIn
        if let allowCellular {
            self.allowCellularBackgroundUpload = allowCellular
        }
    }
    
    func clearAll() {
        serverURL = ""
        internalServerURL = ""
        internalNetworkSSID = ""
        apiKey = ""
        isLoggedIn = false
        backgroundUploadEnabled = false
        allowCellularBackgroundUpload = true
        lastProcessedChangeToken = nil
    }
    
    // MARK: - Keychain Operations
    
    private func saveAPIKeyToKeychain(_ apiKey: String) -> OSStatus {
        guard let data = apiKey.data(using: .utf8) else { return errSecParam }

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecAttrAccessGroup as String: keychainAccessGroup
        ]

        let status = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if status == errSecItemNotFound {
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(query as CFDictionary, nil)
        }
        return status
    }

    private func loadAPIKeyFromKeychain() -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        
        query[kSecAttrAccessGroup as String] = keychainAccessGroup
        
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        
        if status == errSecSuccess, let data = result as? Data {
            return String(data: data, encoding: .utf8)
        }
        
        return nil
    }
    
    @discardableResult
    private func deleteAPIKeyFromKeychain() -> OSStatus {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        
        query[kSecAttrAccessGroup as String] = keychainAccessGroup
        
        return SecItemDelete(query as CFDictionary)
    }
}
