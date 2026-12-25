import CoreLocation
import SwiftUI

struct LoginView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @EnvironmentObject var migrationManager: MigrationManager

    // Live WiFi SSID detection shared with NetworkSettingsView
    @ObservedObject private var networkReachability = NetworkReachability.shared

    @State private var serverURL = ""
    @State private var internalServerURL = ""
    @State private var wifiSSID = ""
    @State private var email = ""
    @State private var password = ""
    @State private var isPasswordVisible = false
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showAdvancedSettings = false

    @FocusState private var focusedField: Field?

    enum Field: Hashable {
        case serverURL
        case internalServerURL
        case wifiSSID
        case email
        case password
    }

    // WiFi detection mirrors the permission gating in NetworkSettingsView
    private var needsLocationPermission: Bool {
        let status = networkReachability.locationAuthorizationStatus
        return status == .notDetermined || status == .denied || status == .restricted
    }

    private var needsPreciseLocation: Bool {
        let status = networkReachability.locationAuthorizationStatus
        let hasPermission = status == .authorizedWhenInUse || status == .authorizedAlways
        return hasPermission && !networkReachability.isPreciseLocationEnabled
    }

    private var isValidInput: Bool {
        !serverURL.trimmed.isEmpty && !email.trimmed.isEmpty && !password.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                headerSection

                if migrationManager.requiresReLogin {
                    reLoginNoticeSection
                }

                fieldsSection

                VStack(spacing: 16) {
                    if let errorMessage {
                        InlineMessage(text: errorMessage)
                            .transition(.opacity)
                    }

                    PrimaryButton(
                        title: isLoading ? L10n.Login.buttonConnecting : L10n.Login.button,
                        isLoading: isLoading,
                        action: login
                    )
                    .disabled(!isValidInput)
                }

                backgroundUploadNoteSection
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 32)
            .setupColumn()
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.basedOnSize)
        .animation(.default, value: errorMessage)
        .sensoryFeedback(.error, trigger: errorMessage) { _, message in message != nil }
        .onChange(of: [serverURL, email, password]) { errorMessage = nil }
        .onChange(of: errorMessage) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(spacing: 16) {
            Image("BrandMark")
                .resizable()
                .frame(width: 88, height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 10, y: 5)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text(L10n.Login.title)
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)

                Text(L10n.Login.subtitle)
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
        }
    }

    // MARK: - Fields

    private var fieldsSection: some View {
        VStack(spacing: 20) {
            field(L10n.Login.serverURL, .serverURL) {
                TextField(L10n.Login.serverURLPlaceholder, text: $serverURL)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .submitLabel(.next)
                    .onSubmit { focusedField = showAdvancedSettings ? .internalServerURL : .email }
            }

            advancedSettingsSection

            field(L10n.Login.email, .email) {
                TextField(L10n.Login.emailPlaceholder, text: $email)
                    .keyboardType(.emailAddress)
                    .textContentType(.username)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .password }
            }

            field(L10n.Login.password, .password) {
                HStack {
                    Group {
                        if isPasswordVisible {
                            TextField(L10n.Login.passwordPlaceholder, text: $password)
                        } else {
                            SecureField(L10n.Login.passwordPlaceholder, text: $password)
                        }
                    }
                    .textContentType(.password)
                    .submitLabel(.go)
                    .onSubmit {
                        if isValidInput { login() }
                    }

                    Button {
                        isPasswordVisible.toggle()
                    } label: {
                        Image(systemName: isPasswordVisible ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, -12)
                    .padding(.trailing, -12)
                    .accessibilityLabel(isPasswordVisible ? L10n.Login.hidePassword : L10n.Login.showPassword)
                }
            }
        }
    }

    private func field(
        _ title: String,
        _ field: Field,
        hint: String? = nil,
        @ViewBuilder input: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .accessibilityHidden(true)

            input()
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: field)
                .accessibilityLabel(title)
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .background(
                    Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.tint, lineWidth: 2)
                        .opacity(focusedField == field ? 1 : 0)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .onTapGesture { focusedField = field }

            if let hint {
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Advanced Settings

    private var advancedSettingsSection: some View {
        DisclosureGroup(L10n.Login.advancedSettings, isExpanded: $showAdvancedSettings) {
            VStack(alignment: .leading, spacing: 20) {
                field(L10n.Login.internalServerURL, .internalServerURL, hint: L10n.Login.internalServerURLHint) {
                    TextField(L10n.Login.internalServerURLPlaceholder, text: $internalServerURL)
                        .keyboardType(.URL)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .wifiSSID }
                }

                field(L10n.Settings.wifiSSID, .wifiSSID, hint: L10n.Settings.wifiSSIDHint) {
                    TextField(L10n.Settings.wifiSSIDPlaceholder, text: $wifiSSID)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .email }
                }

                wifiDetectionSection
            }
            .padding(.top, 16)
            .onAppear { NetworkReachability.shared.refresh() }
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private var wifiDetectionSection: some View {
        if let detectedSSID = networkReachability.currentSSID, !detectedSSID.isEmpty {
            Button {
                wifiSSID = detectedSSID
            } label: {
                Label("\(L10n.Settings.useCurrentWiFi) (\(detectedSSID))", systemImage: "wifi")
            }
            .buttonStyle(.bordered)
        } else if needsLocationPermission {
            permissionPrompt(
                hint: L10n.Settings.locationPermissionHint,
                action: L10n.Settings.grantLocationPermission,
                symbol: "location.fill"
            ) {
                // System prompt only appears for .notDetermined; denied/restricted must go through Settings
                if networkReachability.locationAuthorizationStatus == .notDetermined {
                    networkReachability.requestLocationPermission()
                } else {
                    openAppSettings()
                }
            }
        } else if needsPreciseLocation {
            permissionPrompt(
                hint: L10n.Settings.preciseLocationHint,
                action: L10n.Settings.openSettings,
                symbol: "gear",
                perform: openAppSettings
            )
        } else {
            Label(L10n.Settings.wifiNotDetected, systemImage: "wifi.slash")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func permissionPrompt(
        hint: String,
        action: String,
        symbol: String,
        perform: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(hint)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: perform) {
                Label(action, systemImage: symbol)
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Notices

    private var reLoginNoticeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(L10n.Login.reLoginNoticeTitle, systemImage: "info.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.tint)

            Text(L10n.Login.reLoginNoticeMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .cardBackground()
    }

    private var backgroundUploadNoteSection: some View {
        VStack(spacing: 4) {
            Text(L10n.Login.backgroundUploadNoteMessage)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if let url = URL(string: L10n.Login.backgroundUploadNoteLink) {
                Link(L10n.Login.backgroundUploadNoteLearnMore, destination: url)
                    .frame(minHeight: 44)
            }
        }
        .font(.footnote)
    }

    // MARK: - Actions

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func login() {
        focusedField = nil
        errorMessage = nil
        isLoading = true

        let address = ServerAddress.normalized(serverURL)
        let internalAddress = ServerAddress.normalized(internalServerURL)
        let ssid = wifiSSID.trimmed

        Task { @MainActor in
            defer { isLoading = false }
            do {
                let accessToken = try await ImmichAPIService.shared.login(
                    email: email.trimmed,
                    password: password,
                    serverURL: address
                )
                try settingsManager.login(
                    serverURL: address,
                    apiKey: accessToken,
                    internalServerURL: internalAddress.isEmpty ? nil : internalAddress,
                    ssid: ssid.isEmpty ? nil : ssid
                )
            } catch {
                errorMessage = UserFacingError.message(for: error, context: .login)
            }
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

#Preview {
    LoginView()
        .environmentObject(SettingsManager())
        .environmentObject(MigrationManager())
}
