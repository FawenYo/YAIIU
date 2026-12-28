import Foundation
import Photos
import SwiftUI

/// BackgroundUploadManager - Manages the iOS 26.1 background upload extension state
@available(iOS 26.1, *)
class BackgroundUploadManager: ObservableObject {
    static let shared = BackgroundUploadManager()
    private struct ProxyHealthResponse: Decodable {
        let status: String
        let time: String
    }
    
    /// Whether background upload is enabled
    @Published var isEnabled: Bool = false
    
    /// Error message
    @Published var errorMessage: String?
    
    /// Upload statistics
    @Published var uploadedCount: Int = 0
    @Published var pendingCount: Int = 0
    
    private let sharedSettings = SharedSettings.shared
    private let database = BackgroundUploadDatabase.shared
    
    private init() {
        let actualEnabled = PHPhotoLibrary.shared().uploadJobExtensionEnabled
        isEnabled = actualEnabled
        sharedSettings.backgroundUploadEnabled = actualEnabled
        updateStatistics()
    }
    
    // MARK: - Public Methods
    
    func enableBackgroundUpload() async throws {
        logInfo("Enabling background upload extension...", category: .upload)
        
        // Check photo library permission
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized else {
            let error = BackgroundUploadError.photoLibraryNotAuthorized
            await MainActor.run {
                self.errorMessage = error.localizedDescription
            }
            logWarning("Photo library not authorized: \(status)", category: .upload)
            throw error
        }
        
        // Check if user is logged in
        guard sharedSettings.isLoggedIn else {
            let error = BackgroundUploadError.notLoggedIn
            await MainActor.run {
                self.errorMessage = error.localizedDescription
            }
            logWarning("Not logged in", category: .upload)
            throw error
        }

        try await validateImmichProxyServer()
        let startsOver = prepareUploadDestination()

        // Enable the extension
        let library = PHPhotoLibrary.shared()

        // iOS keeps the extension enabled across a reinstall, together with the
        // jobs of the previous install. Those fill the job limit, still upload
        // with the old login, and iOS did not start the new extension while they
        // were there. Disabling drops them.
        if startsOver, library.uploadJobExtensionEnabled {
            do {
                try setExtensionEnabled(false)
                logInfo("Dropped background upload jobs of a previous login", category: .upload)
            } catch {
                logWarning("Could not drop background upload jobs of a previous login: \(error.localizedDescription)", category: .upload)
            }
        }

        // Enabling an already-enabled extension may fail (including PhotoKit error
        // 3202 on older iOS versions). Honor the system state and skip redundant calls.
        guard !library.uploadJobExtensionEnabled else {
            await MainActor.run {
                self.isEnabled = true
                self.sharedSettings.backgroundUploadEnabled = true
                self.errorMessage = nil
            }
            logInfo("Background upload extension already enabled", category: .upload)
            return
        }

        do {
            try setExtensionEnabled(true)

            await MainActor.run {
                self.isEnabled = true
                self.sharedSettings.backgroundUploadEnabled = true
                self.errorMessage = nil
            }

            logInfo("Background upload extension enabled successfully", category: .upload)

        } catch {
            if let nsError = error as NSError? {
                logError("Failed to enable background upload extension: domain=\(nsError.domain) code=\(nsError.code)", category: .upload)
            } else {
                logError("Failed to enable background upload extension: \(error.localizedDescription)", category: .upload)
            }
            await MainActor.run {
                self.errorMessage = error.localizedDescription
            }
            throw error
        }
    }

    private func setExtensionEnabled(_ enabled: Bool) throws {
        let library = PHPhotoLibrary.shared()
        if #available(iOS 27.0, *) {
            if enabled {
                try library.enableUploadJobExtension(with: nil)
            } else {
                try library.disableUploadJobExtension()
            }
        } else {
            try library.setUploadJobExtensionEnabled(enabled)
        }
    }

    /// Switches the upload state to the current login; true when it was set up
    /// for another one or not at all. Left to the extension's first run, this
    /// could clear server flags the app has verified by then, and every photo
    /// would look like it is missing on the server.
    private func prepareUploadDestination() -> Bool {
        guard let identity = sharedSettings.uploadDestinationIdentity else { return false }
        do {
            return try database.ensureDestinationIdentity(
                identity, initialServerMatch: sharedSettings.initialServerMatch
            )
        } catch {
            logWarning("Could not prepare the upload destination; the extension retries it: \(error.localizedDescription)", category: .upload)
            return false
        }
    }

    func disableBackgroundUpload() async throws {
        logInfo("Disabling background upload extension...", category: .upload)
        
        let library = PHPhotoLibrary.shared()

        // Skip a redundant disable call when PhotoKit already reports it disabled.
        guard library.uploadJobExtensionEnabled else {
            clearUnfinishedJobs()
            await MainActor.run {
                self.isEnabled = false
                self.sharedSettings.backgroundUploadEnabled = false
                self.errorMessage = nil
            }
            logInfo("Background upload extension already disabled", category: .upload)
            return
        }

        do {
            try setExtensionEnabled(false)
            clearUnfinishedJobs()
            await MainActor.run {
                self.isEnabled = false
                self.sharedSettings.backgroundUploadEnabled = false
                self.errorMessage = nil
            }

            logInfo("Background upload extension disabled successfully", category: .upload)
            
        } catch {
            await MainActor.run {
                self.errorMessage = error.localizedDescription
            }
            logError("Failed to disable background upload extension: \(error.localizedDescription)", category: .upload)
            throw error
        }
    }

    private func clearUnfinishedJobs() {
        let cleared = database.clearUnfinishedJobs()
        if cleared > 0 {
            logInfo("Cleared \(cleared) unfinished background upload job record(s)", category: .upload)
        }
    }
    
    func toggleBackgroundUpload() async throws {
        if isEnabled {
            try await disableBackgroundUpload()
        } else {
            try await enableBackgroundUpload()
        }
    }
    
    func checkExtensionStatus() {
        let library = PHPhotoLibrary.shared()
        let currentStatus = library.uploadJobExtensionEnabled

        if currentStatus != isEnabled {
            isEnabled = currentStatus
            sharedSettings.backgroundUploadEnabled = currentStatus
        }

        updateStatistics()
        Task { await AlbumSyncService.shared.syncIfEnabled() }
    }
    
    func updateStatistics() {
        // Perform database operations on background thread
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let uploaded = self.database.getUploadedCount()
            let pending = self.database.getPendingJobs().count

            // Update published properties on main thread
            DispatchQueue.main.async {
                self.uploadedCount = uploaded
                self.pendingCount = pending
            }
        }
    }
    
    func syncSettings(serverURL: String, apiKey: String, internalServerURL: String? = nil, ssid: String? = nil, allowCellular: Bool? = nil) {
        sharedSettings.syncFromMainApp(
            serverURL: serverURL,
            apiKey: apiKey,
            isLoggedIn: true,
            internalServerURL: internalServerURL,
            ssid: ssid,
            allowCellular: allowCellular
        )
    }
    
    func handleLogout() async {
        if isEnabled {
            try? await disableBackgroundUpload()
        }
        
        sharedSettings.clearAll()
    }

    private func validateImmichProxyServer() async throws {
        let serverURL = sharedSettings.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serverURL.isEmpty else {
            let error = BackgroundUploadError.unknown("Server URL is empty")
            await MainActor.run {
                self.errorMessage = error.localizedDescription
            }
            throw error
        }

        guard let healthURL = URL(string: serverURL)?.appendingPathComponent("health") else {
            let error = BackgroundUploadError.unknown("Invalid server URL: \(serverURL)")
            await MainActor.run {
                self.errorMessage = error.localizedDescription
            }
            throw error
        }

        var request = URLRequest(url: healthURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse,
                httpResponse.statusCode == 200
            else {
                let error = BackgroundUploadError.notUsingImmichProxy
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                }
                logWarning("Background upload blocked: /health does not match immich-proxy", category: .upload)
                throw error
            }

            guard let health = try? JSONDecoder().decode(ProxyHealthResponse.self, from: data),
                health.status.lowercased() == "ok",
                !health.time.isEmpty
            else {
                let error = BackgroundUploadError.notUsingImmichProxy
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                }
                logWarning("Background upload blocked: health response format does not match immich-proxy", category: .upload)
                throw error
            }
        } catch let error as BackgroundUploadError {
            throw error
        } catch {
            let wrappedError = BackgroundUploadError.unknown(error.localizedDescription)
            await MainActor.run {
                self.errorMessage = wrappedError.localizedDescription
            }
            throw wrappedError
        }
    }
}

// MARK: - Error Types

enum BackgroundUploadError: LocalizedError {
    case photoLibraryNotAuthorized
    case notLoggedIn
    case notUsingImmichProxy
    case extensionNotAvailable
    case unknown(String)
    
    var errorDescription: String? {
        switch self {
        case .photoLibraryNotAuthorized:
            return L10n.BackgroundUpload.errorPhotoLibraryNotAuthorized
        case .notLoggedIn:
            return L10n.BackgroundUpload.errorNotLoggedIn
        case .notUsingImmichProxy:
            return L10n.BackgroundUpload.errorNotUsingImmichProxy
        case .extensionNotAvailable:
            return L10n.BackgroundUpload.errorExtensionNotAvailable
        case .unknown(let message):
            return message
        }
    }
}
