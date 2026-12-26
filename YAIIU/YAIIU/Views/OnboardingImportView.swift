import SwiftUI
import UniformTypeIdentifiers

/// View displayed after first login to prompt user for importing Immich SQLite data
struct OnboardingImportView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @ObservedObject var hashManager = HashManager.shared

    @State private var isShowingFilePicker = false
    @State private var selectedFileURL: URL?
    @State private var validationResult: (isValid: Bool, recordCount: Int, errorMessage: String?)?
    @State private var isImporting = false
    @State private var importResult: ImmichSQLiteImporter.ImportResult?
    @State private var importProgress: (current: Int, total: Int) = (0, 0)
    @State private var showingAlert = false
    @State private var alertTitle = ""
    @State private var alertMessage = ""
    
    var body: some View {
        SetupScreen(
            step: 3,
            symbol: symbolName,
            symbolColor: symbolColor,
            title: titleText,
            message: messageText
        ) {
            if let importResult {
                importResultSection(importResult)
            } else if isImporting {
                importingSection
            } else {
                fileSection
            }
        } actions: {
            if importResult != nil {
                PrimaryButton(title: L10n.Onboarding.continue_, action: completeOnboarding)
            } else if !isImporting {
                if validationResult?.isValid == true {
                    PrimaryButton(title: L10n.Onboarding.startImport, action: performImport)
                } else {
                    PrimaryButton(title: L10n.Onboarding.importButton) { isShowingFilePicker = true }
                }
                Button(L10n.Onboarding.skip, action: completeOnboarding)
                    .frame(minHeight: 44)
            }
        }
        .animation(.default, value: isImporting)
        .sheet(isPresented: $isShowingFilePicker) {
            DocumentPicker(fileURL: $selectedFileURL)
        }
        .onChange(of: selectedFileURL) { _, newURL in
            if let url = newURL {
                validateSelectedFile(url)
            }
        }
        .alert(alertTitle, isPresented: $showingAlert) {
            Button(L10n.Import.alertOk, role: .cancel) { }
        } message: {
            Text(alertMessage)
        }
    }

    // MARK: - View Components

    private var symbolName: String {
        guard let importResult else { return "square.and.arrow.down.on.square" }
        return importResult.errorMessage == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    private var symbolColor: Color {
        guard let importResult else { return .accentColor }
        return importResult.errorMessage == nil ? .green : .orange
    }

    private var titleText: String {
        if let importResult {
            return importResult.errorMessage == nil ? L10n.Import.resultSuccess : L10n.Import.resultError
        }
        return isImporting ? L10n.Import.importImporting : L10n.Onboarding.title
    }

    private var messageText: String {
        if let importResult, importResult.errorMessage == nil { return L10n.Import.resultTip }
        return L10n.Onboarding.description
    }

    @ViewBuilder
    private var fileSection: some View {
        if let validationResult {
            VStack(alignment: .leading, spacing: 12) {
                if validationResult.isValid, let selectedFileURL {
                    HStack {
                        Label(selectedFileURL.lastPathComponent, systemImage: "doc.fill")
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button(L10n.Onboarding.changeFile) { isShowingFilePicker = true }
                    }
                    Label {
                        Text(L10n.Onboarding.validationSuccess(validationResult.recordCount))
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    .foregroundStyle(.secondary)
                } else {
                    InlineMessage(
                        text: validationResult.errorMessage ?? L10n.Import.validationFailed,
                        kind: .warning
                    )
                }
            }
            .font(.subheadline)
            .cardBackground()
        }
    }

    private var importingSection: some View {
        VStack(spacing: 8) {
            if importProgress.total > 0 {
                ProgressView(value: Double(importProgress.current), total: Double(importProgress.total))
                Text(L10n.Import.importProgress(importProgress.current, importProgress.total))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .controlSize(.large)
            }
        }
    }

    private func importResultSection(_ result: ImmichSQLiteImporter.ImportResult) -> some View {
        VStack(spacing: 12) {
            LabeledContent(
                L10n.Import.resultImportedRecords,
                value: L10n.Import.validationRecords(result.importedRecords)
            )
            LabeledContent(
                L10n.Import.resultAlreadyOnServer,
                value: L10n.Import.validationRecords(result.alreadyOnServer)
            )
        }
        .cardBackground()
    }

    // MARK: - Actions
    
    private func validateSelectedFile(_ url: URL) {
        let hasAccess = url.startAccessingSecurityScopedResource()
        
        let result = ImmichSQLiteImporter.shared.validateFile(fileURL: url)
        validationResult = result
        
        if hasAccess {
            url.stopAccessingSecurityScopedResource()
        }
    }
    
    private func performImport() {
        guard let url = selectedFileURL else { return }
        
        // Check if hashing is in progress and pause it
        let wasProcessing = hashManager.isProcessing
        if wasProcessing {
            hashManager.stopProcessing()
        }
        
        isImporting = true
        importProgress = (0, 0)
        
        // Give a stopped hash run a moment to finish without freezing the UI.
        let delay: DispatchTimeInterval = wasProcessing ? .milliseconds(500) : .seconds(0)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
            let hasAccess = url.startAccessingSecurityScopedResource()
            
            let result = ImmichSQLiteImporter.shared.importFromFile(fileURL: url) { current, total in
                DispatchQueue.main.async {
                    importProgress = (current, total)
                }
            }
            
            if hasAccess {
                url.stopAccessingSecurityScopedResource()
            }
            
            DispatchQueue.main.async {
                isImporting = false
                importResult = result
                
                // Refresh hash manager cache
                hashManager.refreshStatusCache()
                
                if let error = result.errorMessage {
                    showAlert(title: L10n.Import.alertImportFailed, message: error)
                }
            }
        }
    }
    
    private func completeOnboarding() {
        settingsManager.completeOnboarding()
    }
    
    private func showAlert(title: String, message: String) {
        alertTitle = title
        alertMessage = message
        showingAlert = true
    }
}

#Preview {
    OnboardingImportView()
        .environmentObject(SettingsManager())
}
