import SwiftUI
import Photos

/// Onboarding step that requests full photo library access.
/// Full ".authorized" access (not ".limited") is required so the background upload
/// extension can be enabled later without PHPhotosErrorDomain 3202.
struct PhotoPermissionView: View {
    @EnvironmentObject var settingsManager: SettingsManager

    @State private var status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var isRequesting = false

    @State private var backgroundUploadEnabled = false
    @State private var backgroundUploadLoading = false
    @State private var backgroundUploadError: String?

    private var hasFullAccess: Bool { status == .authorized }
    private var needsUpgrade: Bool { status == .limited || status == .denied || status == .restricted }

    private var backgroundUploadSupported: Bool {
        if #available(iOS 26.1, *) { return true }
        return false
    }

    var body: some View {
        SetupScreen(
            step: 2,
            symbol: hasFullAccess ? "checkmark.circle.fill" : "photo.on.rectangle.angled",
            symbolColor: hasFullAccess ? .green : .accentColor,
            title: L10n.PhotoPermission.title,
            message: L10n.PhotoPermission.description
        ) {
            if needsUpgrade {
                warningCard
            }

            if hasFullAccess && backgroundUploadSupported {
                backgroundUploadCard
            }
        } actions: {
            if status == .notDetermined {
                PrimaryButton(title: L10n.PhotoPermission.grantButton, isLoading: isRequesting, action: requestAccess)
            } else {
                PrimaryButton(title: L10n.PhotoPermission.continue_) {
                    settingsManager.completePhotoPermission()
                }
            }
        }
        .animation(.default, value: status)
        .onAppear {
            status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            loadBackgroundUploadStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            loadBackgroundUploadStatus()
        }
    }

    private var backgroundUploadCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $backgroundUploadEnabled) {
                Text(L10n.BackgroundUpload.title)
                    .font(.headline)
            }
            .disabled(backgroundUploadLoading)
            .onChange(of: backgroundUploadEnabled) { _, newValue in
                toggleBackgroundUpload(enabled: newValue)
            }

            Text(L10n.BackgroundUpload.description)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if let backgroundUploadError {
                InlineMessage(text: backgroundUploadError)
            }
        }
        .cardBackground()
    }

    private var warningCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            InlineMessage(text: L10n.PhotoPermission.limitedWarning, kind: .warning)

            Button(L10n.PhotoPermission.openSettings, action: openSettings)
                .buttonStyle(.bordered)
        }
        .cardBackground()
    }

    private func requestAccess() {
        isRequesting = true
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { newStatus in
            DispatchQueue.main.async {
                self.status = newStatus
                self.isRequesting = false
                self.loadBackgroundUploadStatus()
            }
        }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func loadBackgroundUploadStatus() {
        if #available(iOS 26.1, *) {
            let manager = BackgroundUploadManager.shared
            backgroundUploadEnabled = manager.isEnabled
            backgroundUploadError = manager.errorMessage
        }
    }

    private func toggleBackgroundUpload(enabled: Bool) {
        guard #available(iOS 26.1, *) else { return }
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
                    backgroundUploadEnabled = !enabled
                    backgroundUploadError = error.localizedDescription
                }
            }
        }
    }
}

#Preview {
    PhotoPermissionView()
        .environmentObject(SettingsManager())
}
