import SwiftUI

struct UploadProgressView: View {
    @EnvironmentObject var uploadManager: UploadManager
    @State private var isConfirmingClear = false

    private var hasPendingItems: Bool {
        uploadManager.totalCount > uploadManager.completedCount + uploadManager.failedCount
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PhotoKitBaselineBanner()
                if uploadManager.uploadQueue.isEmpty && !uploadManager.isUploading {
                    emptyStateView
                } else {
                    uploadListView
                }
            }
            .navigationTitle(L10n.UploadProgress.title)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if uploadManager.isUploading {
                        Button(L10n.UploadProgress.pause, systemImage: "pause.fill") {
                            uploadManager.pauseUpload()
                        }
                    } else if hasPendingItems {
                        Button(L10n.UploadProgress.resume, systemImage: "play.fill") {
                            uploadManager.resumeUpload()
                        }
                    }

                    if !uploadManager.isUploading && !uploadManager.uploadQueue.isEmpty {
                        Menu(L10n.UploadProgress.more, systemImage: "ellipsis") {
                            Button(L10n.UploadProgress.clear, systemImage: "trash", role: .destructive) {
                                isConfirmingClear = true
                            }
                        }
                    }
                }
            }
            .alert(L10n.UploadProgress.clear, isPresented: $isConfirmingClear) {
                Button(L10n.UploadProgress.clear, role: .destructive) {
                    uploadManager.clearAllItems()
                }
                Button(L10n.PhotoGrid.cancel, role: .cancel) { }
            } message: {
                Text(L10n.UploadProgress.clearMessage)
            }
            .sensoryFeedback(trigger: uploadManager.isUploading) { wasUploading, isUploading in
                guard wasUploading, !isUploading, !hasPendingItems else { return nil }
                return uploadManager.failedCount > 0 ? .error : .success
            }
        }
    }

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label(L10n.UploadProgress.emptyTitle, systemImage: "checkmark.icloud")
        } description: {
            Text(L10n.UploadProgress.emptyMessage)
            if uploadManager.uploadedCount > 0 {
                Text(L10n.UploadProgress.emptySuccess(uploadManager.uploadedCount))
            }
        }
    }

    private var uploadListView: some View {
        List {
            Section {
                UploadSummary(
                    isUploading: uploadManager.isUploading,
                    stopsInBackground: uploadManager.stopsInBackground,
                    hasPendingItems: hasPendingItems,
                    completed: uploadManager.completedCount,
                    failed: uploadManager.failedCount,
                    total: uploadManager.totalCount,
                    progress: uploadManager.overallProgress,
                    onRetry: uploadManager.retryFailedItems
                )
            }

            Section {
                ForEach(uploadManager.listedItems) { item in
                    UploadItemRow(item: item)
                }
            }
        }
        .listStyle(.insetGrouped)
    }
}

private struct UploadSummary: View {
    let isUploading: Bool
    let stopsInBackground: Bool
    let hasPendingItems: Bool
    let completed: Int
    let failed: Int
    let total: Int
    let progress: Double
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // A queue of nothing but failures has no progress left to report.
            if isUploading || hasPendingItems {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(isUploading ? L10n.UploadProgress.uploading : L10n.UploadProgress.paused)
                            .font(.headline)
                        Spacer()
                        Text(L10n.UploadProgress.count(completed, total))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                    }
                    ProgressView(value: min(1, progress))
                        .tint(isUploading ? Color.accentColor : Color.secondary)
                    if isUploading && stopsInBackground {
                        Text(L10n.UploadProgress.keepOpen)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .animation(.default, value: progress)
                .accessibilityElement(children: .combine)
            }

            if failed > 0 {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        failureMessage
                        Spacer(minLength: 8)
                        retryButton
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        failureMessage
                        retryButton
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var failureMessage: some View {
        Label {
            Text(L10n.UploadProgress.failedCount(failed))
        } icon: {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
        }
        .font(.subheadline.weight(.medium))
    }

    private var retryButton: some View {
        Button(L10n.UploadProgress.retry, action: onRetry)
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
    }
}

struct UploadItemRow: View {
    @ObservedObject var item: UploadItem
    @State private var thumbnail: UIImage?
    @State private var isVisible = false

    private var formats: [String] {
        var formats = [PhotoInfoFormat.formatBadge(fileName: item.filename)].compactMap { $0 }
        if item.hasRAW && !formats.contains("RAW") { formats.append("RAW") }
        return formats
    }

    var body: some View {
        HStack(spacing: 12) {
            thumbnailView

            VStack(alignment: .leading, spacing: 4) {
                Text(item.filename)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(([item.statusText] + (item.status == .failed ? [] : formats)).joined(separator: " · "))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(item.status == .failed ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if item.status == .uploading {
                    ProgressView(value: item.progress)
                }
            }

            Spacer(minLength: 0)

            statusIcon
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .onAppear {
            isVisible = true
            // This row renders at 52pt; 156px covers a 3x display.
            // Do not decode the gallery's much larger preview during uploads.
            ThumbnailCache.shared.getThumbnail(
                for: item.asset, targetSize: CGSize(width: 156, height: 156)
            ) { image, _ in
                Task { @MainActor in
                    // Old cache cancellation is keyed by asset, not consumer.
                    // Preserve shared requests and ignore results for hidden rows.
                    guard isVisible else { return }
                    thumbnail = image
                }
            }
        }
        .onDisappear {
            isVisible = false
            thumbnail = nil
        }
    }

    private var thumbnailView: some View {
        Color(.secondarySystemFill)
            .overlay {
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
    }

    /// The status text already names the state, so the icon is decorative.
    @ViewBuilder
    private var statusIcon: some View {
        Group {
            switch item.status {
            case .pending:
                Image(systemName: "clock").foregroundStyle(.tertiary)
            case .preparing, .processing:
                ProgressView()
            case .uploading:
                EmptyView()
            case .completed:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            }
        }
        .accessibilityHidden(true)
    }
}

#Preview {
    UploadProgressView()
        .environmentObject(UploadManager())
}
