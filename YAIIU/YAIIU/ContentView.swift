import CoreLocation
import Photos
import SwiftUI

// MARK: - URL Identifiable Extension for sheet(item:) support
extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}

struct ContentView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @EnvironmentObject var uploadManager: UploadManager
    @EnvironmentObject var migrationManager: MigrationManager
    @ObservedObject private var languageManager = LanguageManager.shared

    var body: some View {
        Group {
            if settingsManager.isLoggedIn {
                if !settingsManager.hasCompletedInitialSetup {
                    InitialSetupView()
                } else if !settingsManager.hasCompletedPhotoPermission {
                    PhotoPermissionView()
                } else if !settingsManager.hasCompletedOnboarding {
                    OnboardingImportView()
                } else {
                    MainTabView()
                }
            } else {
                LoginView()
            }
        }
        .environment(\.locale, languageManager.locale)
        .alert(L10n.Login.reLoginNoticeTitle, isPresented: $migrationManager.showReLoginDialog) {
            Button(L10n.Login.reLoginConfirm) {
                migrationManager.confirmReLogin(settingsManager: settingsManager)
            }
        } message: {
            Text(L10n.Login.reLoginNoticeMessage)
        }
    }
}

struct MainTabView: View {
    @EnvironmentObject private var uploadManager: UploadManager
    @State private var selectedTab = 0
    @ObservedObject private var languageManager = LanguageManager.shared
    var body: some View {
        TabView(selection: $selectedTab) {
            PhotoGridView()
                .tabItem {
                    Label(L10n.Tab.photos, systemImage: "photo.on.rectangle")
                }
                .tag(0)
            
            UploadProgressView()
                .tabItem {
                    Label(L10n.Tab.upload, systemImage: "arrow.up.circle")
                }
                .badge(uploadManager.totalCount - uploadManager.completedCount)
                .tag(1)
            
            SettingsView()
                .tabItem {
                    Label(L10n.Tab.settings, systemImage: "gear")
                }
                .tag(2)
        }
        .id(languageManager.currentLanguage)
    }
}


/// An in-content status strip. Never attach this to the outer TabView:
/// a parent safe-area inset can displace the child NavigationView toolbar.
/// Each tab places this BELOW its own navigation bar.
struct PhotoKitBaselineBanner: View {
    @ObservedObject private var photoLibraryManager = PhotoLibraryManager.shared

    var body: some View {
        if let progress = photoLibraryManager.foregroundBaselineProgress {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Image(systemName: "externaldrive.badge.timemachine")
                    Text(L10n.PhotoGrid.processingBaseline(progress))
                        .font(.caption)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 8)
                    if progress.total > 0 {
                        Text("\(Int(progress.fraction * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if progress.total > 0 {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
        }
    }
}

/// How much of this device is backed up. Observes the managers on its own because
/// they publish several times a second while photos are checked.
private struct BackupStatistics: View {
    @ObservedObject private var photoLibraryManager = PhotoLibraryManager.shared
    @ObservedObject private var hashManager = HashManager.shared
    /// Nil until it can be told which photos are on the server.
    @State private var missingCount: Int?

    private var isChecking: Bool { hashManager.isProcessing || !hashManager.isSyncStatusCacheReady }

    var body: some View {
        Section(L10n.Settings.statistics) {
            LabeledContent(L10n.Settings.photosOnDevice, value: photoLibraryManager.assetCount, format: .number)
                .task(id: [
                    hashManager.countAffectingStatusGeneration, photoLibraryManager.assetIndexGeneration, isChecking ? 1 : 0
                ]) {
                    await countMissing()
                }
            if let missingCount {
                LabeledContent(
                    L10n.Settings.backedUp, value: max(0, photoLibraryManager.assetCount - missingCount), format: .number
                )
            }
            // Photos that were not checked yet are missing too, so the number is not final before.
            if let missingCount, !isChecking {
                LabeledContent(L10n.SyncStatus.notUploaded, value: missingCount, format: .number)
            } else {
                LabeledContent(L10n.SyncStatus.notUploaded, value: L10n.SyncStatus.checking)
            }
        }
    }

    private func countMissing() async {
        let photos = photoLibraryManager.fetchResult
        let statuses = hashManager.syncStatusCache
        let count = await Task.detached(priority: .userInitiated) { () -> Int? in
            guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited else {
                return DatabaseManager.shared.countNotUploadedVisibleAssets()
            }
            // There is no inventory for Limited Photos, whose selection is small.
            guard let photos else { return nil }
            var count = 0
            PhotoLibraryEnumeration.forEach(in: photos) { asset, _ in
                if statuses[asset.localIdentifier] != .uploaded { count += 1 }
            }
            return count
        }.value
        guard !Task.isCancelled else { return }
        missingCount = count
    }
}

struct SettingsView: View {
    @ObservedObject private var photoLibraryManager = PhotoLibraryManager.shared
    @EnvironmentObject var settingsManager: SettingsManager
    @State private var showingLogoutAlert = false
    @State private var backgroundUploadEnabled = false
    @State private var backgroundUploadLoading = false
    @State private var backgroundUploadError: String?
    @State private var albumSyncError: String?
    @State private var albumSyncAuthorizationGeneration = UUID()
    @State private var lastBackgroundUploadDate: Date?
    
    @ObservedObject private var networkReachability = NetworkReachability.shared
    @ObservedObject private var languageManager = LanguageManager.shared
    
    private var currentServerURL: String {
        if networkReachability.isOnInternalNetwork && !settingsManager.internalServerURL.isEmpty {
            return settingsManager.internalServerURL
        }
        return settingsManager.serverURL
    }
    
    private var isUsingInternalNetwork: Bool {
        networkReachability.isOnInternalNetwork && !settingsManager.internalServerURL.isEmpty
    }
    
    var body: some View {
        NavigationStack {
            List {
                if photoLibraryManager.foregroundBaselineProgress != nil {
                    Section {
                        PhotoKitBaselineBanner()
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                BackupStatistics()

                if #available(iOS 26.1, *) {
                    backgroundUploadSection
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { settingsManager.syncApplePhotosAlbums },
                        set: { enabled in
                            let requestGeneration = UUID()
                            albumSyncAuthorizationGeneration = requestGeneration
                            let requestSessionGeneration = AlbumSyncService.currentSessionGeneration
                            guard enabled else {
                                albumSyncError = nil
                                settingsManager.updateSyncApplePhotosAlbums(false)
                                return
                            }

                            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                            if status == .authorized || status == .limited {
                                albumSyncError = nil
                                settingsManager.updateSyncApplePhotosAlbums(true)
                                Task { await AlbumSyncService.shared.syncIfEnabled() }
                                return
                            }
                            guard status == .notDetermined else {
                                albumSyncError = status == .restricted
                                    ? L10n.Settings.albumSyncPermissionRestricted
                                    : L10n.Settings.albumSyncPermissionDenied
                                return
                            }

                            albumSyncError = nil
                            PhotoLibraryManager.shared.requestAuthorization { newStatus in
                                guard requestGeneration == albumSyncAuthorizationGeneration,
                                      requestSessionGeneration == AlbumSyncService.currentSessionGeneration,
                                      settingsManager.isLoggedIn,
                                      settingsManager.syncApplePhotosAlbums == false else { return }
                                guard newStatus == .authorized || newStatus == .limited else {
                                    albumSyncError = newStatus == .restricted
                                        ? L10n.Settings.albumSyncPermissionRestricted
                                        : L10n.Settings.albumSyncPermissionDenied
                                    return
                                }
                                albumSyncError = nil
                                settingsManager.updateSyncApplePhotosAlbums(true)
                                Task { await AlbumSyncService.shared.syncIfEnabled() }
                            }
                        }
                    )) {
                        SettingsLabel(title: L10n.Settings.albumSyncTitle, symbol: "rectangle.stack.fill", color: .orange)
                    }
                    if let albumSyncError {
                        InlineMessage(text: albumSyncError)
                        Button(L10n.PhotoGrid.permissionOpenSettings) {
                            if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(settingsURL)
                            }
                        }
                    }
                } header: {
                    Text(L10n.Settings.albumSyncSection)
                } footer: {
                    Text(L10n.Settings.albumSyncDescription)
                }

                Section(L10n.Settings.serverInfo) {
                    NavigationLink(destination: NetworkSettingsView()) {
                        VStack(alignment: .leading, spacing: 6) {
                            SettingsLabel(title: L10n.Settings.networkSettings, symbol: "network", color: .green)
                            Text(verbatim: "\(isUsingInternalNetwork ? L10n.Settings.usingInternalNetwork : L10n.Settings.usingExternalNetwork) · \(currentServerURL)")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }

                Section {
                    NavigationLink(destination: LanguageSettingsView()) {
                        LabeledContent {
                            Text(languageManager.currentLanguage.displayName)
                        } label: {
                            SettingsLabel(title: L10n.Settings.language, symbol: "globe", color: .indigo)
                        }
                    }
                    NavigationLink(destination: AdvancedSettingsView()) {
                        SettingsLabel(title: L10n.Settings.advanced, symbol: "gearshape.2.fill", color: .gray)
                    }
                }

                Section {
                    Button(L10n.Settings.logout, role: .destructive) {
                        showingLogoutAlert = true
                    }
                    .frame(maxWidth: .infinity)
                } footer: {
                    Text(verbatim: "\(L10n.Settings.appVersion) \(BuildInfo.version) (\(BuildInfo.gitSHA))")
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                        .padding(.top, 8)
                }
            }
            .navigationTitle(L10n.Settings.title)
            .onAppear {
                loadBackgroundUploadStatus()
                reconcileAlbumSyncState()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                if #available(iOS 26.1, *) {
                    BackgroundUploadManager.shared.checkExtensionStatus()
                }
                PhotoLibraryManager.shared.requestAuthorization()
                reconcileAlbumSyncState()
                if settingsManager.syncApplePhotosAlbums {
                    Task { await AlbumSyncService.shared.syncIfEnabled() }
                }
            }
            .alert(L10n.Settings.logoutConfirmTitle, isPresented: $showingLogoutAlert) {
                Button(L10n.Settings.logoutCancel, role: .cancel) { }
                Button(L10n.Settings.logout, role: .destructive) {
                    settingsManager.logout()
                }
            } message: {
                Text(L10n.Settings.logoutConfirmMessage)
            }
        }
    }

    @available(iOS 26.1, *)
    private var backgroundUploadSection: some View {
        Section {
            Toggle(isOn: $backgroundUploadEnabled) {
                SettingsLabel(title: L10n.BackgroundUpload.title, symbol: "arrow.up", color: .blue)
            }
            .disabled(backgroundUploadLoading)
            .onChange(of: backgroundUploadEnabled) { _, newValue in
                toggleBackgroundUpload(enabled: newValue)
            }

            if let backgroundUploadError {
                InlineMessage(text: backgroundUploadError)
            }

            if backgroundUploadEnabled {
                Toggle(L10n.BackgroundUpload.allowCellular, isOn: Binding(
                    get: { settingsManager.allowCellularBackgroundUpload },
                    set: { settingsManager.updateAllowCellularBackgroundUpload($0) }
                ))

                LabeledContent(L10n.BackgroundUpload.lastUploadLabel) {
                    if let lastBackgroundUploadDate {
                        Text(lastBackgroundUploadDate, format: .relative(presentation: .named))
                    } else {
                        Text(L10n.BackgroundUpload.neverUploaded)
                    }
                }
            }
        } header: {
            Text(L10n.BackgroundUpload.sectionAutoUpload)
        } footer: {
            Text(L10n.BackgroundUpload.description)
        }
    }

    private func loadBackgroundUploadStatus() {
        if #available(iOS 26.1, *) {
            let manager = BackgroundUploadManager.shared
            backgroundUploadEnabled = manager.isEnabled
            backgroundUploadError = manager.errorMessage
        }
        lastBackgroundUploadDate = SharedSettings.shared.lastBackgroundUploadAt
    }
    
    private func toggleBackgroundUpload(enabled: Bool) {
        if #available(iOS 26.1, *) {
            let manager = BackgroundUploadManager.shared
            guard enabled != manager.isEnabled else { return }
            
            backgroundUploadLoading = true
            backgroundUploadError = nil
            
            Task {
                do {
                    if enabled {
                        try await manager.enableBackgroundUpload()
                    } else {
                        try await manager.disableBackgroundUpload()
                    }
                    
                    await MainActor.run {
                        backgroundUploadLoading = false
                        loadBackgroundUploadStatus()
                    }
                } catch {
                    await MainActor.run {
                        backgroundUploadLoading = false
                        backgroundUploadEnabled = manager.isEnabled
                        backgroundUploadError = error.localizedDescription
                    }
                }
            }
        }
    }

    private func reconcileAlbumSyncState() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .authorized || status == .limited {
            albumSyncError = nil
        } else if settingsManager.syncApplePhotosAlbums {
            albumSyncError = status == .restricted
                ? L10n.Settings.albumSyncPermissionRestricted
                : L10n.Settings.albumSyncPermissionDenied
        }
    }
}

// MARK: - Network Settings View

struct NetworkSettingsView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var networkReachability = NetworkReachability.shared
    
    @State private var externalURL: String = ""
    @State private var internalURL: String = ""
    @State private var wifiSSID: String = ""
    /// Set while the entered addresses are tried before saving.
    @State private var addressCheck: Task<Void, Never>?
    @State private var addressProblem = ""
    @State private var isShowingAddressProblem = false
    @FocusState private var focusedField: Field?
    
    private enum Field {
        case externalURL, internalURL, ssid
    }
    
    private var needsLocationPermission: Bool {
        let status = networkReachability.locationAuthorizationStatus
        return status == .notDetermined || status == .denied || status == .restricted
    }
    
    private var needsPreciseLocation: Bool {
        let status = networkReachability.locationAuthorizationStatus
        let hasPermission = status == .authorizedWhenInUse || status == .authorizedAlways
        return hasPermission && !networkReachability.isPreciseLocationEnabled
    }
    
    private var isUsingInternalNetwork: Bool {
        networkReachability.isOnInternalNetwork && !settingsManager.internalServerURL.isEmpty
    }
    
    var body: some View {
        Form {
            // Current status section
            Section(header: Text(L10n.Settings.currentStatus)) {
                HStack {
                    Image(systemName: isUsingInternalNetwork ? "house.fill" : "globe")
                        .foregroundColor(isUsingInternalNetwork ? .green : .accentColor)
                    Text(isUsingInternalNetwork ? L10n.Settings.usingInternalNetwork : L10n.Settings.usingExternalNetwork)
                    Spacer()
                    if let ssid = networkReachability.currentSSID {
                        HStack(spacing: 4) {
                            Image(systemName: "wifi")
                                .font(.caption)
                            Text(ssid)
                                .font(.caption)
                        }
                        .foregroundColor(.secondary)
                    }
                }
            }
            
            // External URL section
            Section(header: Text(L10n.Settings.externalServerURL), footer: Text(L10n.Settings.externalServerURLHint).font(.caption)) {
                TextField(L10n.Settings.externalServerURLPlaceholder, text: $externalURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($focusedField, equals: .externalURL)
            }
            
            // Internal URL section
            Section(header: Text(L10n.Settings.internalServerURL), footer: Text(L10n.Settings.internalServerURLHint).font(.caption)) {
                TextField(L10n.Settings.internalServerURLPlaceholder, text: $internalURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($focusedField, equals: .internalURL)
            }
            
            // WiFi SSID section
            Section(header: Text(L10n.Settings.wifiSSID), footer: Text(L10n.Settings.wifiSSIDHint).font(.caption)) {
                TextField(L10n.Settings.wifiSSIDPlaceholder, text: $wifiSSID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .ssid)
                
                // Use published currentSSID from networkReachability
                if let detectedSSID = networkReachability.currentSSID, !detectedSSID.isEmpty {
                    Button(action: {
                        wifiSSID = detectedSSID
                    }) {
                        HStack {
                            Image(systemName: "wifi")
                            Text(L10n.Settings.useCurrentWiFi)
                            Spacer()
                            Text(detectedSSID)
                                .foregroundColor(.secondary)
                        }
                    }
                } else if !needsLocationPermission && !needsPreciseLocation {
                    HStack {
                        Image(systemName: "wifi.slash")
                            .foregroundColor(.secondary)
                        Text(L10n.Settings.wifiNotDetected)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            
            // Location permission warning
            if needsLocationPermission {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            Image(systemName: "location.slash.fill")
                                .foregroundColor(.orange)
                            Text(L10n.Settings.locationPermissionRequired)
                                .font(.subheadline)
                                .fontWeight(.semibold)
                        }
                        
                        Text(L10n.Settings.locationPermissionHint)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Button(action: {
                            NetworkReachability.shared.requestLocationPermission()
                        }) {
                            HStack {
                                Image(systemName: "location.fill")
                                Text(L10n.Settings.grantLocationPermission)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    }
                    .padding(.vertical, 4)
                }
            }
            
            // Precise location warning
            if needsPreciseLocation {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            Image(systemName: "location.slash.fill")
                                .foregroundColor(.orange)
                            Text(L10n.Settings.preciseLocationRequired)
                                .font(.subheadline)
                                .fontWeight(.semibold)
                        }
                        
                        Text(L10n.Settings.preciseLocationHint)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Button(action: {
                            openLocationSettings()
                        }) {
                            HStack {
                                Image(systemName: "gear")
                                Text(L10n.Settings.openSettings)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .navigationTitle(L10n.Settings.networkSettings)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if addressCheck != nil {
                    ProgressView()
                } else {
                    Button(L10n.Settings.save, action: checkAndSave)
                        .disabled(ServerAddress.normalized(externalURL).isEmpty)
                }
            }
        }
        .alert(L10n.Settings.addressProblem, isPresented: $isShowingAddressProblem) {
            Button(L10n.Settings.saveAnyway) {
                saveSettings()
                dismiss()
            }
            Button(L10n.Settings.keepEditing, role: .cancel) { }
        } message: {
            Text(addressProblem)
        }
        .onDisappear {
            // Leaving during the check must not lose what the user saved.
            guard let addressCheck else { return }
            addressCheck.cancel()
            saveSettings()
        }
        .onAppear {
            externalURL = settingsManager.serverURL
            internalURL = settingsManager.internalServerURL
            wifiSSID = settingsManager.internalNetworkSSID
            // Trigger refresh to update currentSSID via async method
            NetworkReachability.shared.refresh()
        }
    }
    
    /// Without this, a mistyped address only shows as photos that no longer sync.
    private func checkAndSave() {
        focusedField = nil
        let external = ServerAddress.normalized(externalURL)
        let internalAddress = ServerAddress.normalized(internalURL)
        var addresses: [String] = []
        if external != settingsManager.serverURL { addresses.append(external) }
        // The internal address can only be tried from its own Wi-Fi.
        if !internalAddress.isEmpty, internalAddress != settingsManager.internalServerURL,
           networkReachability.currentSSID == wifiSSID.trimmingCharacters(in: .whitespacesAndNewlines) {
            addresses.append(internalAddress)
        }

        addressCheck = Task {
            for address in addresses {
                do {
                    _ = try await ImmichAPIService.shared.getCurrentUser(
                        serverURL: address, apiKey: settingsManager.apiKey
                    )
                } catch {
                    guard !Task.isCancelled else { return }
                    addressCheck = nil
                    addressProblem = "\(address)\n\(UserFacingError.message(for: error, context: .upload))"
                    isShowingAddressProblem = true
                    return
                }
            }
            guard !Task.isCancelled else { return }
            addressCheck = nil
            saveSettings()
            dismiss()
        }
    }

    private func saveSettings() {
        let external = ServerAddress.normalized(externalURL)
        let internalAddress = ServerAddress.normalized(internalURL)
        let ssid = wifiSSID.trimmingCharacters(in: .whitespacesAndNewlines)

        // Update external URL if changed
        if external != settingsManager.serverURL && !external.isEmpty {
            settingsManager.updateServerURL(external)
        }
        
        // Update internal network settings
        settingsManager.updateInternalNetworkSettings(url: internalAddress, ssid: ssid)
    }
    
    private func openLocationSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}

// MARK: - iCloud ID Sync Button

@available(iOS 16, *)
struct CloudIdSyncButton: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @EnvironmentObject var migrationManager: MigrationManager
    
    var body: some View {
        Button(action: {
            Task {
                await migrationManager.triggerCloudIdSync(settingsManager: settingsManager)
            }
        }) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.CloudIdSync.title)
                    statusText
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if migrationManager.isSyncingCloudIds {
                    ProgressView()
                        .scaleEffect(0.8)
                }
            }
        }
        .disabled(migrationManager.isSyncingCloudIds)
    }
    
    @ViewBuilder
    private var statusText: some View {
        if migrationManager.isSyncingCloudIds {
            Text(migrationManager.cloudIdSyncStatus.isEmpty ? L10n.CloudIdSync.syncing : migrationManager.cloudIdSyncStatus)
        } else if let result = migrationManager.cloudIdSyncResult {
            switch result {
            case .success(let count):
                if count > 0 {
                    Text(L10n.CloudIdSync.success(count))
                        .foregroundColor(.green)
                } else {
                    // Show "Completed" instead of "No assets" to avoid user confusion
                    Text(L10n.CloudIdSync.completed)
                        .foregroundColor(.green)
                }
            case .error(let message):
                Text(L10n.CloudIdSync.error(message))
                    .foregroundColor(.red)
            }
        } else if SharedSettings.shared.cloudIdSyncCompleted {
            Text(L10n.CloudIdSync.completed)
                .foregroundColor(.green)
        } else {
            Text(L10n.CloudIdSync.description)
        }
    }
}

// MARK: - Share Sheet

struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]
    
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
        return controller
    }
    
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

#Preview {
    ContentView()
        .environmentObject(SettingsManager())
        .environmentObject(UploadManager())
        .environmentObject(MigrationManager())
}
