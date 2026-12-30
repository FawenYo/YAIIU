import Combine
import SwiftUI
import UIKit

/// Photos and videos stored on the Immich server, grouped by month.
struct RemoteLibraryView: View {
    @EnvironmentObject private var settingsManager: SettingsManager
    @StateObject private var timeline = RemoteTimeline()
    @State private var opened: OpenedAsset?

    private struct OpenedAsset: Identifiable {
        let id: IndexPath
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(L10n.Tab.server)
                .navigationBarTitleDisplayMode(.inline)
        }
        // Runs whenever the tab is opened, so finished uploads show up.
        .task(id: settingsManager.serverURL) {
            timeline.connect { [settingsManager] in
                RemoteConnection(serverURL: settingsManager.activeServerURL, accessToken: settingsManager.apiKey)
            }
            await timeline.refresh(keepingUnchangedMonths: true)
        }
        .fullScreenCover(item: $opened) { opened in
            RemoteAssetViewer(timeline: timeline, position: opened.id) { lastPosition in
                self.opened = nil
                timeline.reveal(lastPosition)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch timeline.phase {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label(L10n.PhotoDetail.loadFailed, systemImage: "exclamationmark.icloud")
            } description: {
                Text(message)
            } actions: {
                retryButton.buttonStyle(.borderedProminent)
            }
        case .loaded:
            RemoteGrid(timeline: timeline) { opened = OpenedAsset(id: $0) }
                .ignoresSafeArea()
                .overlay {
                    if timeline.months.isEmpty {
                        ContentUnavailableView(
                            L10n.PhotoGrid.emptyLibraryTitle,
                            systemImage: "photo.on.rectangle",
                            description: Text(L10n.RemoteLibrary.emptyMessage)
                        )
                        // Pull-to-refresh belongs to the grid underneath.
                        .allowsHitTesting(false)
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if let message = timeline.refreshError {
                        HStack {
                            InlineMessage(text: message)
                            retryButton
                        }
                        .cardBackground()
                        .padding()
                    }
                }
        }
    }

    private var retryButton: some View {
        Button(L10n.InitialSetup.retry) {
            Task { await timeline.refresh() }
        }
    }
}

// MARK: - Grid

/// Square cells under month titles that stay visible while their month scrolls.
private final class MonthGridLayout: SquareGridLayout {
    override init(spacing: CGFloat, horizontalPadding: CGFloat) {
        super.init(spacing: spacing, horizontalPadding: horizontalPadding)
        // A vertical layout ignores the width.
        headerReferenceSize = CGSize(width: 1, height: UIFontMetrics(forTextStyle: .headline).scaledValue(for: 40))
        sectionInset.bottom = 12
        sectionHeadersPinToVisibleBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Pinned titles move with every scrolled frame.
    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool { true }
}

private struct RemoteGrid: UIViewRepresentable {
    let timeline: RemoteTimeline
    let onSelect: (IndexPath) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(timeline: timeline, onSelect: onSelect) }

    func makeUIView(context: Context) -> UICollectionView {
        let collectionView = UICollectionView(
            frame: .zero, collectionViewLayout: MonthGridLayout(spacing: 2, horizontalPadding: 1)
        )
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        context.coordinator.attach(to: collectionView)
        return collectionView
    }

    func updateUIView(_ collectionView: UICollectionView, context: Context) {
        context.coordinator.onSelect = onSelect
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
        private static let cellIdentifier = "RemoteGridCell"
        private static let headerIdentifier = "RemoteMonthHeader"

        private let timeline: RemoteTimeline
        var onSelect: (IndexPath) -> Void
        private weak var collectionView: UICollectionView?
        private var changesSubscription: AnyCancellable?
        private var pendingMonthLoad: Task<Void, Never>?

        init(timeline: RemoteTimeline, onSelect: @escaping (IndexPath) -> Void) {
            self.timeline = timeline
            self.onSelect = onSelect
        }

        func attach(to collectionView: UICollectionView) {
            self.collectionView = collectionView
            collectionView.register(RemoteGridCell.self, forCellWithReuseIdentifier: Self.cellIdentifier)
            collectionView.register(
                RemoteMonthHeader.self,
                forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                withReuseIdentifier: Self.headerIdentifier
            )
            collectionView.dataSource = self
            collectionView.delegate = self

            let refreshControl = UIRefreshControl()
            refreshControl.addTarget(self, action: #selector(handleRefresh(_:)), for: .valueChanged)
            collectionView.refreshControl = refreshControl

            changesSubscription = timeline.changes.sink { [weak self] change in self?.apply(change) }
        }

        private func apply(_ change: RemoteTimeline.Change) {
            guard let collectionView else { return }
            switch change {
            case .reload:
                collectionView.reloadData()
            case .month(let section):
                guard section < collectionView.numberOfSections,
                      collectionView.numberOfItems(inSection: section) == timeline.months[section].count else {
                    collectionView.reloadData()
                    return
                }
                for indexPath in collectionView.indexPathsForVisibleItems where indexPath.section == section {
                    show(indexPath, in: collectionView.cellForItem(at: indexPath))
                }
            case .reveal(let position):
                guard position.section < collectionView.numberOfSections,
                      position.item < collectionView.numberOfItems(inSection: position.section),
                      !collectionView.indexPathsForVisibleItems.contains(position) else { return }
                collectionView.scrollToItem(at: position, at: .centeredVertically, animated: false)
            }
        }

        private func show(_ indexPath: IndexPath, in cell: UICollectionViewCell?) {
            guard let cell = cell as? RemoteGridCell else { return }
            cell.show(timeline.asset(at: indexPath), from: timeline)
        }

        /// Loads what is on screen after a short pause, so dragging the scroll bar
        /// through years does not request every month on the way.
        private func scheduleMonthLoad() {
            guard pendingMonthLoad == nil else { return }
            pendingMonthLoad = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                pendingMonthLoad = nil
                let sections = Set(collectionView?.indexPathsForVisibleItems.map(\.section) ?? [])
                for section in sections where !timeline.isLoaded(month: section) {
                    Task { await self.timeline.loadMonth(section) }
                }
            }
        }

        @objc private func handleRefresh(_ sender: UIRefreshControl) {
            Task {
                await timeline.refresh()
                sender.endRefreshing()
            }
        }

        // MARK: Data source and delegate

        func numberOfSections(in collectionView: UICollectionView) -> Int { timeline.months.count }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            timeline.months[section].count
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: Self.cellIdentifier, for: indexPath)
            show(indexPath, in: cell)
            return cell
        }

        func collectionView(
            _ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath
        ) -> UICollectionReusableView {
            let view = collectionView.dequeueReusableSupplementaryView(
                ofKind: kind, withReuseIdentifier: Self.headerIdentifier, for: indexPath
            )
            (view as? RemoteMonthHeader)?.show(timeline.months[indexPath.section])
            return view
        }

        func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            // A prefetched cell can predate its month, or have lost its download.
            show(indexPath, in: cell)
            if !timeline.isLoaded(month: indexPath.section) { scheduleMonthLoad() }
        }

        func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            (cell as? RemoteGridCell)?.cancelLoading()
        }

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            guard timeline.asset(at: indexPath) != nil else { return }
            onSelect(indexPath)
        }
    }
}

// MARK: - Cells

private final class RemoteGridCell: UICollectionViewCell {
    private let imageView = UIImageView()
    private let durationLabel = UILabel()
    private let favoriteIcon = UIImageView(image: UIImage(systemName: "heart.fill"))
    private var asset: RemoteAsset?
    private var loadTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemFill
        contentView.clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        imageView.frame = contentView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(imageView)

        durationLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        durationLabel.textColor = .white
        favoriteIcon.isHidden = true
        favoriteIcon.tintColor = .white
        favoriteIcon.preferredSymbolConfiguration = .init(pointSize: 13)

        let badges = UIStackView(arrangedSubviews: [durationLabel, favoriteIcon])
        badges.spacing = 4
        badges.translatesAutoresizingMaskIntoConstraints = false
        badges.layer.shadowOpacity = 0.6
        badges.layer.shadowRadius = 2
        badges.layer.shadowOffset = .zero
        contentView.addSubview(badges)
        NSLayoutConstraint.activate([
            badges.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 6),
            badges.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6)
        ])

        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        show(nil, from: nil)
    }

    /// Safe to repeat: keeps the picture of an unchanged asset and restarts a
    /// download that was cancelled or failed.
    func show(_ asset: RemoteAsset?, from timeline: RemoteTimeline?) {
        if asset != self.asset {
            cancelLoading()
            self.asset = asset
            imageView.image = asset.flatMap(RemoteImageLoader.shared.cachedThumbnail)
            durationLabel.text = asset.flatMap(Self.durationText)
            durationLabel.isHidden = durationLabel.text == nil
            favoriteIcon.isHidden = asset?.isFavorite != true
        }
        guard let asset, let timeline, imageView.image == nil, loadTask == nil else { return }
        loadTask = Task { [weak self] in
            // The login is read when the load starts, because a logout can come first.
            let image = try? await RemoteImageLoader.shared.image(
                for: asset, size: .thumbnail, connection: timeline.currentConnection
            )
            guard !Task.isCancelled, let self else { return }
            loadTask = nil
            imageView.image = image
        }
    }

    func cancelLoading() {
        loadTask?.cancel()
        loadTask = nil
    }

    /// Built only when assistive technology asks for it.
    override var accessibilityLabel: String? {
        get { asset?.accessibilityTitle ?? L10n.PhotoDetail.loading }
        set {}
    }

    override var accessibilityValue: String? {
        get { asset?.isFavorite == true ? L10n.PhotoGrid.itemFavorite : nil }
        set {}
    }

    private static func durationText(_ asset: RemoteAsset) -> String? {
        guard !asset.isImage, let milliseconds = asset.durationMilliseconds else { return nil }
        let duration = Duration.milliseconds(milliseconds)
        return duration.formatted(.time(pattern: duration < .seconds(3600) ? .minuteSecond : .hourMinuteSecond))
    }
}

private final class RemoteMonthHeader: UICollectionReusableView {
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemBackground
        label.font = .preferredFont(forTextStyle: .headline)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.accessibilityTraits = .header
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: layoutMarginsGuide.trailingAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ month: RemoteTimelineBucket) {
        var style = Date.FormatStyle.dateTime.year().month(.wide).locale(LanguageManager.shared.locale)
        style.timeZone = .gmt
        label.text = month.month?.formatted(style) ?? month.timeBucket
    }
}

extension RemoteAsset {
    @MainActor
    var localizedCaptureDate: String? {
        var style = Date.FormatStyle(date: .long, time: .shortened).locale(LanguageManager.shared.locale)
        // The date already carries the photographer's clock.
        style.timeZone = .gmt
        return localCaptureDate?.formatted(style)
    }

    @MainActor
    var accessibilityTitle: String {
        let kind = isImage ? L10n.PhotoGrid.itemPhoto : L10n.PhotoGrid.itemVideo
        return localizedCaptureDate.map { "\(kind), \($0)" } ?? kind
    }
}
