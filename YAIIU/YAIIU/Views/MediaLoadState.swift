import SwiftUI
import UIKit

enum MediaLoadPhase: Equatable {
    /// `progress` stays nil until PhotoKit reports an iCloud download.
    case loading(progress: Double?)
    case loaded
    case failed
}

/// The picture shown while PhotoKit loads a photo. Quality only goes up: a preview
/// never replaces a sharper image or the final one.
struct PhotoPreviewState {
    private(set) var image: UIImage?
    private(set) var phase = MediaLoadPhase.loading(progress: nil)
    private var hasFinalImage = false
    /// Grid thumbnails can be square crops; any preview of the whole photo beats them.
    private var isCropped = false

    init() {}

    init(placeholder: UIImage?, photoSize: CGSize) {
        image = placeholder
        guard let size = placeholder?.size, size.height > 0,
              photoSize.width > 0, photoSize.height > 0 else { return }
        let relativeRatio = (size.width / size.height) / (photoSize.width / photoSize.height)
        // Small thumbnails round their sides, so equal ratios differ slightly.
        isCropped = abs(relativeRatio - 1) > 0.05
    }

    mutating func startLoading() {
        phase = .loading(progress: nil)
    }

    mutating func updateProgress(_ progress: Double) {
        guard case .loading = phase else { return }
        phase = .loading(progress: progress)
    }

    mutating func receivePreview(_ preview: UIImage) {
        guard !hasFinalImage else { return }
        if let image, !isCropped, Self.pixelCount(preview) <= Self.pixelCount(image) { return }
        image = preview
        isCropped = false
    }

    /// `result` is nil when the request failed. A photo that already has its final
    /// image only lost a zoom upgrade and stays usable.
    mutating func finish(with result: UIImage?) {
        if let result {
            image = result
            hasFinalImage = true
        }
        phase = hasFinalImage ? .loaded : .failed
    }

    private static func pixelCount(_ image: UIImage) -> CGFloat {
        image.size.width * image.size.height * image.scale * image.scale
    }
}

/// Download progress of the photo or video on screen, or a retry button.
struct MediaLoadBadge: View {
    let phase: MediaLoadPhase
    let retry: () -> Void

    var body: some View {
        Group {
            switch phase {
            case .loaded:
                EmptyView()
            case .loading(let progress):
                MediaLoadProgress(progress: progress)
            case .failed:
                Button(action: retry) {
                    Label(L10n.InitialSetup.retry, systemImage: "exclamationmark.icloud")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(.ultraThinMaterial, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(L10n.PhotoDetail.loadFailed), \(L10n.InitialSetup.retry)")
            }
        }
        .environment(\.colorScheme, .dark)
    }
}

private struct MediaLoadProgress: View {
    let progress: Double?

    /// Local photos finish within this delay and never show the badge.
    private static let revealDelay: Duration = .milliseconds(400)
    @State private var isRevealed = false

    var body: some View {
        ZStack {
            if let progress {
                Circle()
                    .stroke(.white.opacity(0.3), lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: max(0.03, progress))
                    .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.2), value: progress)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
            }
        }
        .frame(width: 18, height: 18)
        .padding(8)
        .background(.ultraThinMaterial, in: Circle())
        .opacity(isRevealed ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel(L10n.PhotoDetail.loading)
        .accessibilityValue(progress.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "")
        .task {
            try? await Task.sleep(for: Self.revealDelay)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { isRevealed = true }
        }
    }
}
