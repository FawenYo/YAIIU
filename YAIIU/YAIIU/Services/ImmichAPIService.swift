import Foundation
import Photos
import UIKit

// MARK: - Mobile App Metadata

struct MobileAppMetadata: Codable {
    var iCloudId: String?
    var createdAt: String?
    var adjustmentTime: String?
    var latitude: String?
    var longitude: String?
    var sourceChecksum: String?

    init(iCloudId: String?, createdAt: Date?, adjustmentTime: Date? = nil, latitude: Double? = nil, longitude: Double? = nil, sourceChecksum: String? = nil) {
        self.iCloudId = iCloudId
        
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // The official app stores whole PhotoKit seconds and rewrites the
        // value when its local tuple differs.
        func wholeSeconds(_ date: Date) -> Date {
            Date(timeIntervalSince1970: TimeInterval(Int64(date.timeIntervalSince1970)))
        }

        self.createdAt = createdAt.map { formatter.string(from: wholeSeconds($0)) }
        self.adjustmentTime = adjustmentTime.map { formatter.string(from: wholeSeconds($0)) }
        self.latitude = latitude.map { String($0) }
        self.longitude = longitude.map { String($0) }
        self.sourceChecksum = sourceChecksum
    }

    /// Metadata-only update for an uploaded asset. The PhotoKit tuple
    /// (createdAt, adjustmentTime, location) states which asset version the
    /// server bytes are, so it is written only when `provenVersion`, the
    /// version of a local hash equal to those bytes, is an adjustment
    /// timestamp. Without it the value would claim an unverified version.
    init(iCloudId: String, sourceChecksum: String?, asset: PHAsset?, provenVersion: String?) {
        guard let asset,
              let provenVersion,
              let adjustment = PhotoAssetAdjustmentVersion.adjustmentTimestamp(of: provenVersion) else {
            self.init(iCloudId: iCloudId, createdAt: nil, sourceChecksum: sourceChecksum)
            return
        }
        self.init(
            iCloudId: iCloudId,
            createdAt: asset.creationDate,
            adjustmentTime: adjustment.date,
            latitude: asset.location?.coordinate.latitude,
            longitude: asset.location?.coordinate.longitude,
            sourceChecksum: sourceChecksum
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let iCloudId = iCloudId { try container.encode(iCloudId, forKey: .iCloudId) }
        if let createdAt = createdAt { try container.encode(createdAt, forKey: .createdAt) }
        if let adjustmentTime = adjustmentTime { try container.encode(adjustmentTime, forKey: .adjustmentTime) }
        if let latitude = latitude { try container.encode(latitude, forKey: .latitude) }
        if let longitude = longitude { try container.encode(longitude, forKey: .longitude) }
        if let sourceChecksum = sourceChecksum { try container.encode(sourceChecksum, forKey: .sourceChecksum) }
    }
    
    private enum CodingKeys: String, CodingKey {
        case iCloudId, createdAt, adjustmentTime, latitude, longitude, sourceChecksum
    }
}

struct RemoteAssetMetadataItem: Encodable {
    let key: String
    let value: MobileAppMetadata
    
    static let mobileAppKey = "mobile-app"
}

class ImmichAPIService: NSObject {
    static let shared = ImmichAPIService()
    
    private var uploadSession: URLSession!
    private var uploadDelegates: [Int: UploadTaskDelegate] = [:]
    private let delegateQueue = DispatchQueue(label: "com.yaiiu.upload.delegate", attributes: .concurrent)
    // Keep PhotoKit export/metadata rewriting sequential to protect memory.
    // Once a stream starts, the UploadManager transfer budget (2) bounds
    // actual concurrent network sends independently of this gate.
    private static let uploadPreparationGate = ResourceBudget(limit: 1)
    
    override private init() {
        super.init()
        
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 1800  // 30 minutes
        config.timeoutIntervalForResource = 7200  // 2 hours total per upload
        // Upload-only session has no use for response caching on disk
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        
        uploadSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        logDebug("ImmichAPIService initialized with upload session", category: .api)
    }
    
    func uploadResourceNonBlocking(
        resource: PHAssetResource,
        filename: String,
        mimeType: String,
        deviceAssetId: String,
        createdAt: Date,
        modifiedAt: Date,
        isFavorite: Bool,
        serverURL: String,
        apiKey: String,
        timezone: TimeZone? = nil,
        iCloudId: String? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        adjustmentTime: Date? = nil,
        livePhotoVideoId: String? = nil,
        progressHandler: ((Double) -> Void)? = nil,
        onTransferStarted: (() -> Void)? = nil,
        responseHandler: ((Result<UploadResponse, Error>, Int64) -> Void)? = nil
    ) async throws -> Int64 {
        guard let url = URL(string: "\(serverURL)/api/assets") else {
            logError("Invalid upload URL: \(serverURL)/api/assets", category: .api)
            throw ImmichAPIError.invalidURL
        }


        guard await Self.uploadPreparationGate.acquire(1) else {
            throw CancellationError()
        }
        // A failure at any point during preparation releases the gate. On
        // success it is released when the stream is scheduled, not after the
        // stream finishes writing its bytes.
        var holdsPreparationSlot = true
        defer {
            if holdsPreparationSlot {
                Self.uploadPreparationGate.release(1)
            }
        }
        var ownsPreparedFile = true
        let originalFileURL: URL
        do {
            originalFileURL = try await ResourceFileAccess.tempFile(for: resource)
        } catch {
            throw error
        }

        let fileURL: URL
        do {
            let rewriteTimezone = timezone ?? TimeZone.current
            fileURL = try await Task.detached(priority: .utility) {
                try ImageTimezoneMetadata.addingOffsetIfMissing(
                    to: originalFileURL,
                    filename: filename,
                    mimeType: mimeType,
                    timezone: rewriteTimezone,
                    at: createdAt
                )
            }.value
        } catch {
            try? FileManager.default.removeItem(at: originalFileURL)
            throw error
        }
        defer {
            if ownsPreparedFile {
                try? FileManager.default.removeItem(at: originalFileURL)
                if fileURL != originalFileURL {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
        }
        let sourceChecksum: String?
        if fileURL != originalFileURL {
            sourceChecksum = try await Task.detached(priority: .utility) {
                try FileHasher.sha1Hex(ofFileAt: originalFileURL).hash
            }.value
        } else {
            sourceChecksum = nil
        }
        let boundary = UUID().uuidString

        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime, .withTimeZone]
        dateFormatter.timeZone = timezone ?? TimeZone.current

        let preambleData = Self.buildMultipartPreamble(
            boundary: boundary,
            filename: filename,
            mimeType: mimeType,
            deviceAssetId: deviceAssetId,
            createdAt: createdAt,
            modifiedAt: modifiedAt,
            isFavorite: isFavorite,
            dateFormatter: dateFormatter,
            iCloudId: iCloudId,
            latitude: latitude,
            longitude: longitude,
            sourceChecksum: sourceChecksum,
            adjustmentTime: adjustmentTime,
            livePhotoVideoId: livePhotoVideoId
        )
        let epilogueData = "\r\n--\(boundary)--\r\n".data(using: .utf8)!

        let assetFileSize = ResourceFileAccess.size(of: fileURL)
        let totalContentLength = Int64(preambleData.count) + assetFileSize + Int64(epilogueData.count)

        let fileSizeMB = Double(assetFileSize) / 1024.0 / 1024.0
        let cloudIdInfo = iCloudId != nil ? ", iCloudId: \(iCloudId!.prefix(20))..." : ""
        logDebug("Starting streaming upload: \(filename) (\(String(format: "%.2f", fileSizeMB)) MB)\(cloudIdInfo)", category: .api)

        // A fresh CompositeInputStream is built whenever URLSession requests
        // the body, including authentication challenges and request replay.

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if assetFileSize > 0 {
            request.setValue(String(totalContentLength), forHTTPHeaderField: "Content-Length")
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false

            let taskDelegate = UploadTaskDelegate(
                filename: filename,
                progressHandler: progressHandler,
                completion: { result in
                    switch result {
                    case .success:
                        if !resumed {
                            resumed = true
                            continuation.resume()
                            logWarning("Upload succeeded but onBytesSent was not called for \(filename)", category: .api)
                        }
                    case .failure(let error):
                        if !resumed {
                            resumed = true
                            continuation.resume(throwing: error)
                        }
                    }
                    responseHandler?(result, assetFileSize)
                }
            )

            taskDelegate.onBytesSent = {
                if !resumed {
                    resumed = true
                    continuation.resume()
                } else {
                    logWarning("onBytesSent called but continuation already resumed for \(filename)", category: .api)
                }
            }

            let task = uploadSession.uploadTask(withStreamedRequest: request)
            let taskId = task.taskIdentifier

            taskDelegate.makeBodyStream = {
                CompositeInputStream(
                    preamble: preambleData,
                    fileURL: fileURL,
                    epilogue: epilogueData
                )
            }
            taskDelegate.cleanup = {
                try? FileManager.default.removeItem(at: originalFileURL)
                if fileURL != originalFileURL {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }

            delegateQueue.sync(flags: .barrier) {
                self.uploadDelegates[taskId] = taskDelegate
            }

            // Once a URLSession task owns the resource, keep both temporary
            // files alive until didCompleteWithError (not merely bytes sent).
            // A body-stream replay can happen after the first stream is exhausted.
            ownsPreparedFile = false
            holdsPreparationSlot = false
            Self.uploadPreparationGate.release(1)
            onTransferStarted?()
            task.resume()
        }

        return assetFileSize
    }

    private static func buildMultipartPreamble(
        boundary: String,
        filename: String,
        mimeType: String,
        deviceAssetId: String,
        createdAt: Date,
        modifiedAt: Date,
        isFavorite: Bool,
        dateFormatter: ISO8601DateFormatter,
        iCloudId: String?,
        latitude: Double?,
        longitude: Double?,
        sourceChecksum: String?,
        adjustmentTime: Date?,
        livePhotoVideoId: String?
    ) -> Data {
        var body = Data()

        func appendField(name: String, value: String) {
            let field = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
            body.append(field.data(using: .utf8)!)
        }

        appendField(name: "deviceAssetId", value: deviceAssetId)
        let deviceId = UIDevice.current.identifierForVendor?.uuidString ?? "ios-fawenyo-yaiiu"
        appendField(name: "deviceId", value: deviceId)
        appendField(name: "fileCreatedAt", value: dateFormatter.string(from: createdAt))
        appendField(name: "fileModifiedAt", value: dateFormatter.string(from: modifiedAt))
        appendField(name: "isFavorite", value: String(isFavorite))
        if let livePhotoVideoId {
            appendField(name: "livePhotoVideoId", value: livePhotoVideoId)
        }

        if iCloudId != nil || sourceChecksum != nil {
            let metadata = MobileAppMetadata(
                iCloudId: iCloudId,
                createdAt: createdAt,
                adjustmentTime: adjustmentTime,
                latitude: latitude,
                longitude: longitude,
                sourceChecksum: sourceChecksum
            )
            let item = RemoteAssetMetadataItem(key: RemoteAssetMetadataItem.mobileAppKey, value: metadata)
            if let metadataJSON = try? JSONEncoder().encode([item]),
               let metadataString = String(data: metadataJSON, encoding: .utf8) {
                appendField(name: "metadata", value: metadataString)
            }
        }

        let sanitizedFilename = filename.replacingOccurrences(of: "\"", with: "_")
        let fileHeader = "--\(boundary)\r\nContent-Disposition: form-data; name=\"assetData\"; filename=\"\(sanitizedFilename)\"\r\nContent-Type: \(mimeType)\r\n\r\n"
        body.append(fileHeader.data(using: .utf8)!)

        return body
    }

    
    func getUploadDelegate(for taskId: Int) -> UploadTaskDelegate? {
        var delegate: UploadTaskDelegate?
        delegateQueue.sync {
            delegate = uploadDelegates[taskId]
        }
        return delegate
    }
    private func removeUploadDelegate(for taskId: Int) {
        delegateQueue.sync(flags: .barrier) {
            uploadDelegates.removeValue(forKey: taskId)
        }
    }
    
    func checkAssetExists(checksum: String, serverURL: String, apiKey: String) async throws -> Bool {
        logDebug("Checking if asset exists with checksum: \(checksum.prefix(16))...", category: .api)
        
        guard let url = URL(string: "\(serverURL)/api/search/metadata") else {
            logError("Invalid URL for checkAssetExists", category: .api)
            throw ImmichAPIError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15

        let body: [String: Any] = ["checksum": checksum]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            
            guard let httpResponse = response as? HTTPURLResponse else {
                logError("Invalid response when checking asset existence", category: .api)
                throw ImmichAPIError.invalidResponse
            }
            
            guard httpResponse.statusCode == 200 else {
                let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
                logError("Check asset failed: HTTP \(httpResponse.statusCode) - \(errorMessage)", category: .api)
                throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: errorMessage)
            }
            
            do {
                let searchResponse = try JSONDecoder().decode(SearchMetadataResponse.self, from: data)
                let exists = !searchResponse.assets.items.isEmpty
                logDebug("Asset check result: \(exists ? "exists" : "not found")", category: .api)
                return exists
            } catch {
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let assets = json["assets"] as? [String: Any],
                       let items = assets["items"] as? [[String: Any]] {
                        let exists = !items.isEmpty
                        logDebug("Asset check result (fallback): \(exists ? "exists" : "not found")", category: .api)
                        return exists
                    }
                }
                logWarning("Asset check result: not found (parse failed)", category: .api)
                return false
            }
        } catch let error as ImmichAPIError {
            throw error
        } catch {
            logError("Check asset failed: \(error.localizedDescription)", category: .api)
            throw error
        }
    }
    
    func login(email: String, password: String, serverURL: String) async throws -> String {
        logDebug("Logging in with email: \(email)", category: .api)

        guard let url = URL(string: "\(serverURL)/api/auth/login") else {
            logError("Invalid URL for login", category: .api)
            throw ImmichAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15

        let body: [String: String] = ["email": email, "password": password]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                logError("Invalid response during login", category: .api)
                throw ImmichAPIError.invalidResponse
            }

            guard httpResponse.statusCode == 200 || httpResponse.statusCode == 201 else {
                let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
                logError("Login failed: HTTP \(httpResponse.statusCode) - \(errorMessage)", category: .api)
                throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: errorMessage)
            }

            let loginResponse = try JSONDecoder().decode(LoginResponse.self, from: data)
            logInfo("Login succeeded for user: \(loginResponse.userEmail)", category: .api)
            return loginResponse.accessToken
        } catch let error as ImmichAPIError {
            throw error
        } catch {
            logError("Login failed: \(error.localizedDescription)", category: .api)
            throw error
        }
    }

    func getCurrentUser(serverURL: String, apiKey: String) async throws -> UserInfo {
        logDebug("Fetching current user info", category: .api)

        guard let url = URL(string: "\(serverURL)/api/users/me") else {
            logError("Invalid URL for getCurrentUser", category: .api)
            throw ImmichAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            
            guard let httpResponse = response as? HTTPURLResponse else {
                logError("Invalid response when fetching user info", category: .api)
                throw ImmichAPIError.invalidResponse
            }
            
            guard httpResponse.statusCode == 200 else {
                let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
                logError("Get user failed: HTTP \(httpResponse.statusCode) - \(errorMessage)", category: .api)
                throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: errorMessage)
            }
            
            let userInfo = try JSONDecoder().decode(UserInfo.self, from: data)
            logDebug("User info fetched: \(userInfo.email)", category: .api)
            return userInfo
        } catch let error as ImmichAPIError {
            throw error
        } catch {
            logError("Get user failed: \(error.localizedDescription)", category: .api)
            throw error
        }
    }
    
    func fetchFullSync(userId: String, limit: Int = 10000, lastId: String? = nil, updatedUntil: Date? = nil, serverURL: String, apiKey: String) async throws -> [ServerAsset] {
        logDebug("Fetching full sync: userId=\(userId), limit=\(limit), lastId=\(lastId ?? "nil")", category: .api)
        
        guard let url = URL(string: "\(serverURL)/api/sync/full-sync") else {
            logError("Invalid URL for full-sync", category: .api)
            throw ImmichAPIError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 60
        
        var body: [String: Any] = [
            "userId": userId,
            "limit": limit
        ]
        
        if let lastId = lastId {
            body["lastId"] = lastId
        }
        
        if let updatedUntil = updatedUntil {
            let formatter = ISO8601DateFormatter()
            body["updatedUntil"] = formatter.string(from: updatedUntil)
        }
        
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            
            guard let httpResponse = response as? HTTPURLResponse else {
                logError("Invalid response during full-sync", category: .api)
                throw ImmichAPIError.invalidResponse
            }
            
            guard httpResponse.statusCode == 200 else {
                let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
                logError("Full-sync failed: HTTP \(httpResponse.statusCode) - \(errorMessage)", category: .api)
                throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: errorMessage)
            }
            
            let assets = try JSONDecoder().decode([ServerAsset].self, from: data)
            logDebug("Full-sync returned \(assets.count) assets", category: .api)
            return assets
        } catch let error as ImmichAPIError {
            throw error
        } catch {
            logError("Full-sync failed: \(error.localizedDescription)", category: .api)
            throw error
        }
    }
    
    func fetchDeltaSync(updatedAfter: Date, userIds: [String], serverURL: String, apiKey: String) async throws -> DeltaSyncResponse {
        logDebug("Fetching delta sync: updatedAfter=\(updatedAfter), userIds=\(userIds)", category: .api)
        
        guard let url = URL(string: "\(serverURL)/api/sync/delta-sync") else {
            logError("Invalid URL for delta-sync", category: .api)
            throw ImmichAPIError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 60
        
        let formatter = ISO8601DateFormatter()
        let body: [String: Any] = [
            "updatedAfter": formatter.string(from: updatedAfter),
            "userIds": userIds
        ]
        
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            
            guard let httpResponse = response as? HTTPURLResponse else {
                logError("Invalid response during delta-sync", category: .api)
                throw ImmichAPIError.invalidResponse
            }
            
            guard httpResponse.statusCode == 200 else {
                let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
                logError("Delta-sync failed: HTTP \(httpResponse.statusCode) - \(errorMessage)", category: .api)
                throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: errorMessage)
            }
            
            let deltaResponse = try JSONDecoder().decode(DeltaSyncResponse.self, from: data)
            logDebug("Delta-sync returned: upserted=\(deltaResponse.upserted.count), deleted=\(deltaResponse.deleted.count), needsFullSync=\(deltaResponse.needsFullSync)", category: .api)
            return deltaResponse
        } catch let error as ImmichAPIError {
            throw error
        } catch {
            logError("Delta-sync failed: \(error.localizedDescription)", category: .api)
            throw error
        }
    }
    
    func batchCheckAssets(checksums: [(String, String)], serverURL: String, apiKey: String) async throws -> [(String, Bool)] {
        logDebug("Batch checking \(checksums.count) assets", category: .api)
        var results: [(String, Bool)] = []
        var existsCount = 0
        
        for (localIdentifier, checksum) in checksums {
            do {
                let exists = try await checkAssetExists(checksum: checksum, serverURL: serverURL, apiKey: apiKey)
                results.append((localIdentifier, exists))
                if exists { existsCount += 1 }
            } catch {
                logWarning("Failed to check asset \(localIdentifier): \(error.localizedDescription)", category: .api)
                results.append((localIdentifier, false))
            }
        }
        
        logDebug("Batch check complete: \(existsCount)/\(checksums.count) assets exist on server", category: .api)
        return results
    }
    
    /// Used by delta sync — requires partner userIds.
    func fetchPartners(serverURL: String, apiKey: String) async throws -> [PartnerInfo] {
        logDebug("Fetching partners (shared-with)", category: .api)
        
        guard let url = URL(string: "\(serverURL)/api/partners?direction=shared-with") else {
            logError("Invalid URL for fetchPartners", category: .api)
            throw ImmichAPIError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            
            guard let httpResponse = response as? HTTPURLResponse else {
                logError("Invalid response when fetching partners", category: .api)
                throw ImmichAPIError.invalidResponse
            }
            
            guard httpResponse.statusCode == 200 else {
                let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
                logError("Fetch partners failed: HTTP \(httpResponse.statusCode) - \(errorMessage)", category: .api)
                throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: errorMessage)
            }
            
            let partners = try JSONDecoder().decode([PartnerInfo].self, from: data)
            logDebug("Fetched \(partners.count) partners", category: .api)
            return partners
        } catch let error as ImmichAPIError {
            throw error
        } catch {
            logError("Fetch partners failed: \(error.localizedDescription)", category: .api)
            throw error
        }
    }
    
    /// Links an uploaded still to its paired video so Immich shows one Live Photo.
    func linkLivePhoto(stillId: String, videoId: String, serverURL: String, apiKey: String) async throws {
        guard let url = URL(string: "\(serverURL)/api/assets/\(stillId)") else {
            throw ImmichAPIError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        request.httpBody = try JSONSerialization.data(withJSONObject: ["livePhotoVideoId": videoId])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ImmichAPIError.invalidResponse
        }
        guard httpResponse.statusCode == 200 else {
            let message = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: message)
        }
    }

    func updateAssetsFavorite(assetIds: [String], isFavorite: Bool, serverURL: String, apiKey: String) async throws {
        guard !assetIds.isEmpty else {
            logDebug("No assets to update favorite status", category: .api)
            return
        }
        
        logDebug("Updating favorite status for \(assetIds.count) assets to \(isFavorite)", category: .api)
        
        guard let url = URL(string: "\(serverURL)/api/assets") else {
            logError("Invalid URL for updateAssetsFavorite", category: .api)
            throw ImmichAPIError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        
        let body: [String: Any] = [
            "ids": assetIds,
            "isFavorite": isFavorite
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            
            guard let httpResponse = response as? HTTPURLResponse else {
                logError("Invalid response when updating assets favorite", category: .api)
                throw ImmichAPIError.invalidResponse
            }
            
            guard httpResponse.statusCode == 200 || httpResponse.statusCode == 204 else {
                let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
                logError("Update assets favorite failed: HTTP \(httpResponse.statusCode) - \(errorMessage)", category: .api)
                throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: errorMessage)
            }
            
            logDebug("Successfully updated favorite status for \(assetIds.count) assets", category: .api)
        } catch let error as ImmichAPIError {
            throw error
        } catch {
            logError("Update assets favorite failed: \(error.localizedDescription)", category: .api)
            throw error
        }
    }
    
    func fetchOwnedAlbums(serverURL: String, apiKey: String) async throws -> [ImmichAlbum] {
        guard var components = URLComponents(string: "\(serverURL)/api/albums") else {
            throw ImmichAPIError.invalidURL
        }
        components.queryItems = [URLQueryItem(name: "isOwned", value: "true")]
        guard let url = components.url else { throw ImmichAPIError.invalidURL }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        let (data, response) = try await URLSession.shared.data(for: request)
        try validateResponse(response, data: data, expectedStatusCodes: [200])
        return try JSONDecoder().decode([ImmichAlbum].self, from: data)
    }

    func createAlbum(name: String, serverURL: String, apiKey: String) async throws -> ImmichAlbum {
        guard let url = URL(string: "\(serverURL)/api/albums") else {
            throw ImmichAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        request.httpBody = try JSONSerialization.data(withJSONObject: ["albumName": name])

        let (data, response) = try await URLSession.shared.data(for: request)
        try validateResponse(response, data: data, expectedStatusCodes: [201])
        return try JSONDecoder().decode(ImmichAlbum.self, from: data)
    }

    func addAssets(_ assetIds: [String], toAlbum albumId: String, serverURL: String, apiKey: String) async throws -> Set<String> {
        guard !assetIds.isEmpty else { return [] }
        guard let url = URL(string: "\(serverURL)/api/albums/\(albumId)/assets") else {
            throw ImmichAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: ["ids": assetIds])

        let (data, response) = try await URLSession.shared.data(for: request)
        try validateResponse(response, data: data, expectedStatusCodes: [200])
        struct MembershipResult: Decodable {
            let id: String
            let success: Bool
            let error: String?
            let errorMessage: String?
        }
        struct MembershipResponse: Decodable {
            let count: Int?
            let results: [MembershipResult]?
            let success: [String]?
            let failed: [String]?
        }

        let decoder = JSONDecoder()
        let accepted: Set<String>
        var rejectionDetails: [String] = []
        if let array = try? decoder.decode([MembershipResult].self, from: data) {
            accepted = Set(array.filter { $0.success || $0.error == "duplicate" }.map(\.id))
            rejectionDetails = array.filter { !$0.success && $0.error != "duplicate" }
                .map { "\($0.id): \($0.errorMessage ?? $0.error ?? "missing from response")" }
        } else if let wrapped = try? decoder.decode(MembershipResponse.self, from: data),
                  let success = wrapped.success {
            accepted = Set(success)
        } else if let wrapped = try? decoder.decode(MembershipResponse.self, from: data),
                  let failed = wrapped.failed {
            accepted = Set(assetIds).subtracting(failed)
        } else if let wrapped = try? decoder.decode(MembershipResponse.self, from: data),
                  let results = wrapped.results {
            accepted = Set(results.filter { $0.success || $0.error == "duplicate" }.map(\.id))
            rejectionDetails = results.filter { !$0.success && $0.error != "duplicate" }
                .map { "\($0.id): \($0.errorMessage ?? $0.error ?? "missing from response")" }
        } else {
            throw ImmichAPIError.invalidResponse
        }

        let rejected = Set(assetIds).subtracting(accepted)
        if !rejected.isEmpty {
            logWarning("Album \(albumId) rejected \(rejected.count) memberships: \(rejectionDetails.prefix(10).joined(separator: ", "))", category: .api)
        }
        return rejected
    }

    private func validateResponse(_ response: URLResponse, data: Data, expectedStatusCodes: Set<Int>) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ImmichAPIError.invalidResponse
        }
        guard expectedStatusCodes.contains(httpResponse.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: message)
        }
    }

    // MARK: - Timeline

    /// Months of the user's own timeline, newest first, with their asset counts.
    func fetchTimelineBuckets(serverURL: String, apiKey: String) async throws -> [RemoteTimelineBucket] {
        try await fetchTimeline(path: "buckets", query: [], serverURL: serverURL, apiKey: apiKey)
    }

    func fetchTimelineAssets(timeBucket: String, serverURL: String, apiKey: String) async throws -> [RemoteAsset] {
        let bucket: RemoteTimelineBucketAssets = try await fetchTimeline(
            path: "bucket",
            query: [URLQueryItem(name: "timeBucket", value: timeBucket)],
            serverURL: serverURL,
            apiKey: apiKey
        )
        return bucket.assets
    }

    private func fetchTimeline<Response: Decodable>(
        path: String, query: [URLQueryItem], serverURL: String, apiKey: String
    ) async throws -> Response {
        guard var components = URLComponents(string: "\(serverURL)/api/timeline/\(path)") else {
            throw ImmichAPIError.invalidURL
        }
        // Without withStacked the server lists every photo of a stack.
        components.queryItems = query + [
            URLQueryItem(name: "visibility", value: "timeline"),
            URLQueryItem(name: "order", value: "desc")
        ]
        guard let url = components.url else { throw ImmichAPIError.invalidURL }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        let (data, response) = try await URLSession.shared.data(for: request)
        try validateResponse(response, data: data, expectedStatusCodes: [200])
        return try JSONDecoder().decode(Response.self, from: data)
    }

    /// Streams AssetsV2 events and hands them to `onBatch` in chunks of at most
    /// `syncBatchSize`, without acknowledging checkpoints. An error thrown by
    /// `onBatch` cancels the request and is rethrown.
    func streamAssets(
        serverURL: String,
        apiKey: String,
        onBatch: ([StreamAsset]) throws -> Void
    ) async throws -> SyncStreamSummary {
        logDebug("Fetching assets via sync stream", category: .api)
        // AssetsV2 replaces the deprecated AssetsV1 request type in Immich 3.0.
        let bytes = try await openSyncStream(types: ["AssetsV2"], serverURL: serverURL, apiKey: apiKey)
        do {
            var assetCount = 0
            let summary = try await Self.parseAssetStream(bytes) { batch in
                assetCount += batch.count
                try onBatch(batch)
            }
            logDebug("Asset stream returned \(assetCount) assets and \(summary.acks.count) checkpoints", category: .api)
            return summary
        } catch {
            bytes.task.cancel()
            logError("Asset stream failed: \(error.localizedDescription)", category: .api)
            throw error
        }
    }

    /// Streams AssetMetadataV1 changes for the mobile-app key in batches,
    /// without acknowledging checkpoints.
    func streamAssetMetadata(
        serverURL: String,
        apiKey: String,
        onBatch: (AssetMetadataChanges) throws -> Void
    ) async throws -> SyncStreamSummary {
        logDebug("Fetching asset metadata via sync stream", category: .api)
        let bytes = try await openSyncStream(types: ["AssetMetadataV1"], serverURL: serverURL, apiKey: apiKey)
        do {
            var upserts = 0
            var deletes = 0
            let summary = try await Self.parseAssetMetadataStream(bytes) { changes in
                upserts += changes.iCloudIdUpserts.count
                deletes += changes.iCloudIdDeletes.count
                try onBatch(changes)
            }
            logDebug(
                "Sync stream returned \(upserts) iCloudId upserts, \(deletes) deletes, and \(summary.acks.count) checkpoints",
                category: .api
            )
            return summary
        } catch {
            bytes.task.cancel()
            logError("Sync stream failed: \(error.localizedDescription)", category: .api)
            throw error
        }
    }

    private func openSyncStream(types: [String], serverURL: String, apiKey: String) async throws -> URLSession.AsyncBytes {
        guard let url = URL(string: "\(serverURL)/api/sync/stream") else {
            logError("Invalid URL for sync stream", category: .api)
            throw ImmichAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 300
        request.httpBody = try JSONSerialization.data(withJSONObject: ["types": types])

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await URLSession.shared.bytes(for: request)
        } catch {
            logError("Sync stream \(types.joined(separator: ",")) failed: \(error.localizedDescription)", category: .api)
            throw error
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            logError("Invalid response from sync stream", category: .api)
            throw ImmichAPIError.invalidResponse
        }
        guard httpResponse.statusCode == 200 else {
            let errorMessage = (try? await Self.errorMessage(from: bytes)) ?? "Unknown error"
            logError("Sync stream \(types.joined(separator: ",")) failed: HTTP \(httpResponse.statusCode) - \(errorMessage)", category: .api)
            throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: errorMessage)
        }
        return bytes
    }

    /// Sends ack values to the server to mark events as processed, enabling incremental stream next call.
    func sendSyncAck(acks: [String], serverURL: String, apiKey: String) async throws {
        logDebug("Sending sync ack: \(acks)", category: .api)
        try await changeSyncAcks(method: "POST", body: ["acks": acks], serverURL: serverURL, apiKey: apiKey)
    }

    /// Makes the next asset stream send every asset again. Deletions and
    /// metadata keep their checkpoints.
    func forgetAssetCheckpoint(serverURL: String, apiKey: String) async throws {
        try await changeSyncAcks(method: "DELETE", body: ["types": ["AssetV2"]], serverURL: serverURL, apiKey: apiKey)
    }

    private func changeSyncAcks(method: String, body: [String: Any], serverURL: String, apiKey: String) async throws {
        guard let url = URL(string: "\(serverURL)/api/sync/ack") else {
            throw ImmichAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ImmichAPIError.invalidResponse
        }

        guard httpResponse.statusCode == 200 || httpResponse.statusCode == 204 else {
            let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
            logError("Sync ack \(method) failed: HTTP \(httpResponse.statusCode) - \(errorMessage)", category: .api)
            throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: errorMessage)
        }
    }

    /// Rows per SQLite commit. Larger commits write each dirty index page
    /// once instead of once per batch; 5k events stay a few MB in memory.
    static let syncBatchSize = 5_000

    static func parseAssetMetadataStream(_ data: Data) -> AssetMetadataStreamResult {
        var parser = AssetMetadataStreamParser()
        forEachStreamObject(in: data, description: "Asset metadata stream") { parser.consume($0) }
        let changes = parser.drainPending()
        return AssetMetadataStreamResult(
            iCloudIdUpserts: changes.iCloudIdUpserts,
            sourceChecksumUpserts: changes.sourceChecksumUpserts,
            adjustmentVersionUpserts: changes.adjustmentVersionUpserts,
            iCloudIdDeletes: changes.iCloudIdDeletes,
            acksByType: parser.summary.acksByType,
            state: parser.summary.state
        )
    }

    static func parseAssetMetadataStream<Bytes: AsyncSequence>(
        _ bytes: Bytes,
        batchSize: Int = syncBatchSize,
        onBatch: (AssetMetadataChanges) throws -> Void
    ) async throws -> SyncStreamSummary where Bytes.Element == UInt8 {
        var parser = AssetMetadataStreamParser()
        try await forEachStreamObject(in: bytes, description: "Asset metadata stream") { object in
            parser.consume(object)
            if parser.pendingCount >= batchSize {
                try onBatch(parser.drainPending())
            }
        }
        if parser.pendingCount > 0 {
            try onBatch(parser.drainPending())
        }
        return parser.summary
    }

    static func parseAssetStream(_ data: Data) -> AssetStreamResult {
        var parser = AssetStreamParser()
        forEachStreamObject(in: data, description: "Asset stream") { parser.consume($0) }
        let summary = parser.summary
        return AssetStreamResult(assets: parser.drainPending(), acksByType: summary.acksByType, state: summary.state)
    }

    static func parseAssetStream<Bytes: AsyncSequence>(
        _ bytes: Bytes,
        batchSize: Int = syncBatchSize,
        onBatch: ([StreamAsset]) throws -> Void
    ) async throws -> SyncStreamSummary where Bytes.Element == UInt8 {
        var parser = AssetStreamParser()
        try await forEachStreamObject(in: bytes, description: "Asset stream") { object in
            parser.consume(object)
            if parser.pendingCount >= batchSize {
                try onBatch(parser.drainPending())
            }
        }
        if parser.pendingCount > 0 {
            try onBatch(parser.drainPending())
        }
        return parser.summary
    }

    private struct AssetMetadataStreamParser {
        private var pending = AssetMetadataChanges()
        private(set) var pendingCount = 0
        private var acksByType: [String: String] = [:]
        private var state: SyncStreamResultState = .data

        var summary: SyncStreamSummary {
            SyncStreamSummary(acksByType: acksByType, state: state)
        }

        mutating func drainPending() -> AssetMetadataChanges {
            defer {
                pending = AssetMetadataChanges()
                pendingCount = 0
            }
            return pending
        }

        mutating func consume(_ object: [String: Any]) {
            guard let type = object["type"] as? String else {
                return
            }

            switch type {
            case "AssetMetadataV1":
                guard let eventData = object["data"] as? [String: Any],
                      let assetId = eventData["assetId"] as? String,
                      let key = eventData["key"] as? String,
                      let value = eventData["value"] as? [String: Any]
                else {
                    return
                }
                guard key == RemoteAssetMetadataItem.mobileAppKey else {
                    collectLatestAck(from: object, into: &acksByType)
                    return
                }
                if let iCloudId = value["iCloudId"] as? String, !iCloudId.isEmpty {
                    pending.iCloudIdUpserts[assetId] = iCloudId
                    pending.iCloudIdDeletes.remove(assetId)
                    pendingCount += 1
                }
                if let sourceChecksum = value["sourceChecksum"] as? String,
                   sourceChecksum.range(of: "^[0-9a-fA-F]{40}$", options: .regularExpression) != nil {
                    pending.sourceChecksumUpserts[assetId] = sourceChecksum.lowercased()
                    pendingCount += 1
                }
                // Both apps write createdAt with every PhotoKit tuple; without
                // it a missing adjustmentTime means unknown, not unedited.
                if value["createdAt"] is String,
                   let adjustmentVersion = PhotoAssetAdjustmentVersion.make(
                       immichAdjustmentTime: value["adjustmentTime"] as? String
                   ) {
                    pending.adjustmentVersionUpserts[assetId] = adjustmentVersion
                    pendingCount += 1
                }
                guard pending.iCloudIdUpserts[assetId] != nil
                    || pending.sourceChecksumUpserts[assetId] != nil
                    || pending.adjustmentVersionUpserts[assetId] != nil else {
                    return
                }
                collectLatestAck(from: object, into: &acksByType)
            case "AssetMetadataDeleteV1":
                guard let eventData = object["data"] as? [String: Any],
                      let assetId = eventData["assetId"] as? String,
                      let key = eventData["key"] as? String
                else {
                    return
                }
                guard key == RemoteAssetMetadataItem.mobileAppKey else {
                    collectLatestAck(from: object, into: &acksByType)
                    return
                }
                pending.iCloudIdDeletes.insert(assetId)
                pending.iCloudIdUpserts.removeValue(forKey: assetId)
                pendingCount += 1
                collectLatestAck(from: object, into: &acksByType)
            case "SyncAckV1":
                collectLatestAck(from: object, into: &acksByType)
            case "SyncResetV1":
                if let ack = validResetAck(from: object) {
                    state = .reset(ack: ack)
                }
            default:
                break
            }
        }
    }

    private struct AssetStreamParser {
        private var pending: [StreamAsset] = []
        private var acksByType: [String: String] = [:]
        private var state: SyncStreamResultState = .data

        var pendingCount: Int { pending.count }

        var summary: SyncStreamSummary {
            SyncStreamSummary(acksByType: acksByType, state: state)
        }

        mutating func drainPending() -> [StreamAsset] {
            defer { pending = [] }
            return pending
        }

        mutating func consume(_ object: [String: Any]) {
            guard let type = object["type"] as? String else {
                return
            }

            switch type {
            case "AssetV2":
                guard let entityData = object["data"] as? [String: Any],
                      let id = entityData["id"] as? String,
                      let checksum = entityData["checksum"] as? String,
                      let ownerId = entityData["ownerId"] as? String,
                      !ownerId.isEmpty
                else {
                    return
                }
                pending.append(StreamAsset(
                    id: id,
                    checksum: checksum,
                    originalFileName: entityData["originalFileName"] as? String,
                    fileCreatedAt: entityData["fileCreatedAt"] as? String,
                    type: entityData["type"] as? String,
                    ownerId: ownerId,
                    deletedAt: entityData["deletedAt"] as? String,
                    livePhotoVideoId: entityData["livePhotoVideoId"] as? String
                ))
                collectLatestAck(from: object, into: &acksByType)
            case "AssetDeleteV1":
                guard let entityData = object["data"] as? [String: Any],
                      let assetId = entityData["assetId"] as? String
                else {
                    return
                }
                pending.append(StreamAsset.deleted(id: assetId))
                collectLatestAck(from: object, into: &acksByType)
            case "SyncAckV1":
                collectLatestAck(from: object, into: &acksByType)
            case "SyncResetV1":
                if let ack = validResetAck(from: object) {
                    state = .reset(ack: ack)
                }
            default:
                break
            }
        }
    }

    private static func errorMessage(from bytes: URLSession.AsyncBytes) async throws -> String {
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
        }
        return String(data: data, encoding: .utf8) ?? "Unknown error"
    }

    private static func forEachStreamObject(
        in data: Data,
        description: String,
        _ body: ([String: Any]) throws -> Void
    ) rethrows {
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            try consumeStreamLine(line, description: description, body)
        }
    }

    /// Parses NDJSON as bytes arrive so neither the response body nor every
    /// decoded line is resident at once; only the current line is buffered.
    private static func forEachStreamObject<Bytes: AsyncSequence>(
        in bytes: Bytes,
        description: String,
        _ body: ([String: Any]) throws -> Void
    ) async throws where Bytes.Element == UInt8 {
        var line: [UInt8] = []
        line.reserveCapacity(4096)
        for try await byte in bytes {
            if byte == UInt8(ascii: "\n") {
                if !line.isEmpty {
                    try consumeStreamLine(line, description: description, body)
                    line.removeAll(keepingCapacity: true)
                }
            } else {
                line.append(byte)
            }
        }
        if !line.isEmpty {
            try consumeStreamLine(line, description: description, body)
        }
    }

    private static func consumeStreamLine<Line: Sequence>(
        _ line: Line,
        description: String,
        _ body: ([String: Any]) throws -> Void
    ) rethrows where Line.Element == UInt8 {
        // JSONSerialization returns autoreleased Foundation objects; drain them
        // per line or a large stream retains every decoded event until return.
        try autoreleasepool {
            let object: Any
            do {
                object = try JSONSerialization.jsonObject(with: Data(line))
            } catch {
                logError("\(description) JSON deserialization failed: \(error.localizedDescription)", category: .api)
                return
            }
            if let object = object as? [String: Any] {
                try body(object)
            }
        }
    }

    private static func validResetAck(from object: [String: Any]) -> String? {
        guard object["data"] is [String: Any],
              let ack = object["ack"] as? String,
              let separator = ack.firstIndex(of: "|"),
              ack[..<separator] == "SyncResetV1",
              !ack[ack.index(after: separator)...].isEmpty,
              !ack[ack.index(after: separator)...].contains("|")
        else {
            return nil
        }

        return ack
    }

    private static func collectLatestAck(
        from object: [String: Any],
        into acksByType: inout [String: String]
    ) {
        guard let type = object["type"] as? String,
              type != "SyncCompleteV1",
              let ack = object["ack"] as? String,
              let separator = ack.firstIndex(of: "|"),
              separator != ack.startIndex
        else {
            return
        }

        let ackType = String(ack[..<separator])
        acksByType[ackType] = ack
    }



    func updateBulkAssetMetadata(items: [MetadataUpdateItem], serverURL: String, apiKey: String) async throws {
        guard !items.isEmpty else {
            logDebug("No metadata items to update", category: .api)
            return
        }
        
        logDebug("Updating metadata for \(items.count) assets", category: .api)
        
        guard let url = URL(string: "\(serverURL)/api/assets/metadata") else {
            logError("Invalid URL for updateBulkAssetMetadata", category: .api)
            throw ImmichAPIError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 60
        
        request.httpBody = try JSONEncoder().encode(["items": items])
        
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            
            guard let httpResponse = response as? HTTPURLResponse else {
                logError("Invalid response when updating bulk metadata", category: .api)
                throw ImmichAPIError.invalidResponse
            }
            
            guard httpResponse.statusCode == 200 else {
                let errorMessage = String(data: data, encoding: .utf8) ?? "Unknown error"
                // Callers own the outcome: a rejected batch is split and retried.
                logDebug("Bulk metadata update rejected: HTTP \(httpResponse.statusCode) - \(errorMessage)", category: .api)
                throw ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: errorMessage)
            }
            
            logDebug("Successfully updated metadata for \(items.count) assets", category: .api)
        } catch let error as ImmichAPIError {
            throw error
        } catch {
            logDebug("Bulk metadata update failed: \(error.localizedDescription)", category: .api)
            throw error
        }
    }
}
struct ImmichAlbum: Decodable {
    let id: String
    let albumName: String
}

struct MetadataUpdateItem: Encodable {
    let assetId: String
    let key: String
    let value: MobileAppMetadata
}

// MARK: - Error Types

enum ImmichAPIError: LocalizedError {
    case invalidURL
    case invalidResponse
    case serverError(statusCode: Int, message: String)
    case uploadFailed(reason: String)
    
    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid URL"
        case .invalidResponse:
            return "Invalid server response"
        case .serverError(let statusCode, let message):
            return "Server error (\(statusCode)): \(message)"
        case .uploadFailed(let reason):
            return "Upload failed: \(reason)"
        }
    }
}

// MARK: - Response Types

struct StreamAsset {
    let id: String
    let checksum: String
    let originalFileName: String?
    let fileCreatedAt: String?
    let type: String?
    let ownerId: String?
    /// Soft-delete timestamp from an AssetV2 payload. The AssetDeleteV1 delete
    /// event carries no timestamp, so this stays nil for those records.
    let deletedAt: String?
    /// Set for AssetDeleteV1 delete events, which only carry the asset id.
    let deleteEvent: Bool
    let livePhotoVideoId: String?

    init(
        id: String,
        checksum: String,
        originalFileName: String?,
        fileCreatedAt: String?,
        type: String?,
        ownerId: String?,
        deletedAt: String?,
        deleteEvent: Bool = false,
        livePhotoVideoId: String? = nil
    ) {
        self.id = id
        self.checksum = checksum
        self.originalFileName = originalFileName
        self.fileCreatedAt = fileCreatedAt
        self.type = type
        self.ownerId = ownerId
        self.deletedAt = deletedAt
        self.deleteEvent = deleteEvent
        self.livePhotoVideoId = livePhotoVideoId
    }

    var isDeleted: Bool { deleteEvent || deletedAt != nil }

    /// Builds a record representing a server-side deletion (AssetDeleteV1 entity),
    /// which only carries the asset id. Consumers only use `id` for deleted records.
    static func deleted(id: String) -> StreamAsset {
        StreamAsset(
            id: id,
            checksum: "",
            originalFileName: nil,
            fileCreatedAt: nil,
            type: nil,
            ownerId: nil,
            deletedAt: nil,
            deleteEvent: true
        )
    }
}

enum SyncStreamResultState {
    case data
    case reset(ack: String)
}

struct AssetMetadataStreamResult {
    let iCloudIdUpserts: [String: String]
    let sourceChecksumUpserts: [String: String]
    var adjustmentVersionUpserts: [String: String] = [:]
    let iCloudIdDeletes: Set<String>
    let acksByType: [String: String]
    let state: SyncStreamResultState

    var acks: [String] { Array(acksByType.values) }

    var resetAck: String? {
        guard case .reset(let ack) = state else { return nil }
        return ack
    }
}

struct AssetStreamResult {
    let assets: [StreamAsset]
    let acksByType: [String: String]
    let state: SyncStreamResultState

    var acks: [String] { Array(acksByType.values) }

    var resetAck: String? {
        guard case .reset(let ack) = state else { return nil }
        return ack
    }
}

struct SyncStreamSummary {
    let acksByType: [String: String]
    let state: SyncStreamResultState

    var acks: [String] { Array(acksByType.values) }

    var resetAck: String? {
        guard case .reset(let ack) = state else { return nil }
        return ack
    }
}

struct AssetMetadataChanges {
    var iCloudIdUpserts: [String: String] = [:]
    var sourceChecksumUpserts: [String: String] = [:]
    var adjustmentVersionUpserts: [String: String] = [:]
    var iCloudIdDeletes: Set<String> = []
}

struct LoginResponse: Codable {
    let accessToken: String
    let userId: String
    let userEmail: String
    let name: String
}

struct UploadResponse: Codable {
    let id: String
    /// Current Immich servers report "created", "replaced" or "duplicate".
    let status: String?
    /// Older servers sent a boolean instead of `status`.
    let duplicate: Bool?

    var isDuplicate: Bool { status == "duplicate" || duplicate == true }
}

struct UserInfo: Codable {
    let id: String
    let email: String
    let name: String
    
    enum CodingKeys: String, CodingKey {
        case id
        case email
        case name
    }
}

struct ServerAsset: Codable {
    let id: String
    let checksum: String
    let originalFileName: String?
    let type: String?
    let updatedAt: String?
    let metadata: [RemoteAssetMetadata]?
    
    enum CodingKeys: String, CodingKey {
        case id
        case checksum
        case originalFileName
        case type
        case updatedAt
        case metadata
    }
    
    var iCloudId: String? {
        guard let metadata = metadata else { return nil }
        for item in metadata {
            if item.key == RemoteAssetMetadataItem.mobileAppKey {
                return item.value?.iCloudId
            }
        }
        return nil
    }
}

struct RemoteAssetMetadata: Codable {
    let key: String
    let value: RemoteAssetMetadataValue?
}

struct RemoteAssetMetadataValue: Codable {
    let iCloudId: String?
    let createdAt: String?
    let adjustmentTime: String?
    let latitude: String?
    let longitude: String?
}

struct DeltaSyncResponse: Codable {
    let upserted: [ServerAsset]
    let deleted: [String]
    let needsFullSync: Bool
    
    enum CodingKeys: String, CodingKey {
        case upserted
        case deleted
        case needsFullSync
    }
}

struct PartnerInfo: Codable {
    let id: String
    let email: String
    let name: String
    
    enum CodingKeys: String, CodingKey {
        case id
        case email
        case name
    }
}

struct SearchMetadataResponse: Codable {
    let assets: AssetSearchResult
    
    struct AssetSearchResult: Codable {
        let items: [AssetItem]
        let total: Int?
        let count: Int?
        
        enum CodingKeys: String, CodingKey {
            case items
            case total
            case count
        }
    }
    
    struct AssetItem: Codable {
        let id: String
        let checksum: String?
        
        enum CodingKeys: String, CodingKey {
            case id
            case checksum
        }
    }
}

// MARK: - Upload Task Delegate

class UploadTaskDelegate {
    let filename: String
    let progressHandler: ((Double) -> Void)?
    let completion: (Result<UploadResponse, Error>) -> Void

    var responseData = Data()
    var onBytesSent: (() -> Void)?
    var bytesSentCallbackFired = false
    var lastReportedPercent = -1
    var makeBodyStream: (() -> InputStream?)?
    var cleanup: (() -> Void)?

    init(
        filename: String,
        progressHandler: ((Double) -> Void)?,
        completion: @escaping (Result<UploadResponse, Error>) -> Void
    ) {
        self.filename = filename
        self.progressHandler = progressHandler
        self.completion = completion
    }
}

// MARK: - URLSessionTaskDelegate

extension ImmichAPIService: URLSessionTaskDelegate, URLSessionDataDelegate {

    // MARK: Streamed upload body provider

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping (InputStream?) -> Void
    ) {
        guard let delegate = getUploadDelegate(for: task.taskIdentifier) else {
            completionHandler(nil)
            return
        }
        let stream = delegate.makeBodyStream?()
        if stream == nil {
            logError("Unable to recreate upload body stream for \(delegate.filename)", category: .api)
        }
        completionHandler(stream)
    }

    // MARK: Upload progress

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard let delegate = getUploadDelegate(for: task.taskIdentifier) else { return }
    
        guard totalBytesExpectedToSend > 0 else { return }
    
        let progress = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
        // Coalesce per-chunk callbacks into whole-percent main-thread hops.
        let percent = Int(progress * 100)
        if percent != delegate.lastReportedPercent {
            delegate.lastReportedPercent = percent
            DispatchQueue.main.async {
                delegate.progressHandler?(progress)
            }
        }

        if !delegate.bytesSentCallbackFired && totalBytesExpectedToSend > 0 && totalBytesSent >= totalBytesExpectedToSend {
            delegate.bytesSentCallbackFired = true
            logDebug("Upload bytes fully sent for \(delegate.filename)", category: .api)
            delegate.onBytesSent?()
        }
    }
    
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        guard let delegate = getUploadDelegate(for: dataTask.taskIdentifier) else { return }
        delegate.responseData.append(data)
    }
    
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let taskId = task.taskIdentifier
        guard let delegate = getUploadDelegate(for: taskId) else { return }
        
        defer {
            delegate.cleanup?()
            removeUploadDelegate(for: taskId)
        }
        
        if let error = error {
            let nsError = error as NSError
            logError(
                "Upload failed for \(delegate.filename): \(error.localizedDescription) " +
                "(domain=\(nsError.domain), code=\(nsError.code))",
                category: .api
            )
            delegate.completion(.failure(error))
            return
        }
        
        guard let httpResponse = task.response as? HTTPURLResponse else {
            logError("Invalid response during upload of \(delegate.filename)", category: .api)
            delegate.completion(.failure(ImmichAPIError.invalidResponse))
            return
        }
        
        guard httpResponse.statusCode == 200 || httpResponse.statusCode == 201 else {
            let errorMessage = String(data: delegate.responseData, encoding: .utf8) ?? "Unknown error"
            logError("Upload failed for \(delegate.filename): HTTP \(httpResponse.statusCode) - \(errorMessage)", category: .api)
            delegate.completion(.failure(ImmichAPIError.serverError(statusCode: httpResponse.statusCode, message: errorMessage)))
            return
        }
        
        do {
            let uploadResponse = try JSONDecoder().decode(UploadResponse.self, from: delegate.responseData)
            
            if uploadResponse.isDuplicate {
                logDebug("Upload completed (duplicate): \(delegate.filename), immichId: \(uploadResponse.id)", category: .api)
            } else {
                logDebug("Upload completed: \(delegate.filename), immichId: \(uploadResponse.id)", category: .api)
            }
            
            delegate.completion(.success(uploadResponse))
        } catch {
            logError("Failed to parse upload response for \(delegate.filename): \(error.localizedDescription)", category: .api)
            delegate.completion(.failure(error))
        }
    }
}
