import SwiftUI

// MARK: - Buttons

/// Full-width main action of a screen.
struct PrimaryButton: View {
    let title: String
    var isLoading = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isLoading { ProgressView() }
                Text(title).fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(isLoading)
    }
}

/// Round button over a full-screen photo or video.
struct ViewerBarButton: View {
    let title: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .floatingCapsule()
        .accessibilityLabel(title)
    }
}

// MARK: - Setup Flow

/// Shared frame of the setup steps. Content scrolls at large text sizes while
/// the actions stay reachable at the bottom.
struct SetupScreen<Content: View, Actions: View>: View {
    static var stepCount: Int { 3 }

    let step: Int
    let symbol: String
    var symbolColor: Color = .accentColor
    let title: String
    let message: String
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    @ScaledMetric(relativeTo: .largeTitle) private var symbolSize: CGFloat = 60

    var body: some View {
        ScrollView {
            VStack(spacing: 32) {
                stepIndicator

                VStack(spacing: 16) {
                    Image(systemName: symbol)
                        .font(.system(size: min(symbolSize, 96)))
                        .foregroundStyle(symbolColor)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(minHeight: 84)
                        .accessibilityHidden(true)

                    Text(title)
                        .font(.title.bold())
                        .accessibilityAddTraits(.isHeader)

                    Text(message)
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)

                content
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .setupColumn()
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 12) { actions }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .setupColumn()
        }
    }

    private var stepIndicator: some View {
        HStack(spacing: 6) {
            ForEach(1...Self.stepCount, id: \.self) { index in
                Capsule()
                    .fill(index <= step ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                    .frame(width: 28, height: 4)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(L10n.Onboarding.step(step, Self.stepCount))
    }
}

extension View {
    /// Keeps forms at a readable width on iPad.
    func setupColumn() -> some View {
        frame(maxWidth: 480).frame(maxWidth: .infinity)
    }

    func cardBackground() -> some View {
        padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// Floating control surface: Liquid Glass where available, material before iOS 26.
    @ViewBuilder
    func floatingCapsule() -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.interactive(), in: .capsule)
        } else {
            background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        }
    }
}

// MARK: - Inline Messages

struct InlineMessage: View {
    enum Kind {
        case error
        case warning

        var symbol: String {
            self == .error ? "exclamationmark.circle.fill" : "exclamationmark.triangle.fill"
        }

        var color: Color { self == .error ? .red : .orange }
    }

    let text: String
    var kind: Kind = .error

    var body: some View {
        Label {
            Text(text)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: kind.symbol).foregroundStyle(kind.color)
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Settings Row Icon

/// Label with the tinted square icon used by system Settings.
struct SettingsLabel: View {
    let title: String
    let symbol: String
    let color: Color

    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 28

    var body: some View {
        Label {
            Text(title).foregroundStyle(Color.primary)
        } icon: {
            Image(systemName: symbol)
                .font(.system(size: side * 0.52, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: side, height: side)
                .background(color, in: RoundedRectangle(cornerRadius: side * 0.24, style: .continuous))
        }
    }
}

// MARK: - Sync Status

extension PhotoSyncStatus {
    /// Each state has its own shape so it stays readable without color.
    var symbolName: String {
        switch self {
        case .pending: return "cloud"
        case .processing, .checking: return "arrow.triangle.2.circlepath"
        case .notUploaded: return "icloud.and.arrow.up"
        case .uploaded: return "checkmark.icloud.fill"
        case .error: return "exclamationmark.icloud.fill"
        }
    }

    var localizedTitle: String {
        switch self {
        case .pending: return L10n.SyncStatus.pending
        case .processing, .checking: return L10n.SyncStatus.checking
        case .notUploaded: return L10n.SyncStatus.notUploaded
        case .uploaded: return L10n.SyncStatus.uploaded
        case .error: return L10n.SyncStatus.error
        }
    }
}
