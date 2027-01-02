import SwiftUI
import Photos
import Combine
import UIKit

// MARK: - Photo Filter Options

enum PhotoFilterOption: String, CaseIterable, Identifiable, Sendable {
    case all
    case notUploaded
    case favorites
    case album
    
    var id: String { rawValue }
    
    var localizedTitle: String {
        switch self {
        case .all:
            return L10n.PhotoGrid.filterAll
        case .notUploaded:
            return L10n.PhotoGrid.filterNotUploaded
        case .favorites:
            return L10n.PhotoGrid.filterFavorites
        case .album:
            return L10n.PhotoGrid.filterAlbum
        }
    }
    
    var iconName: String {
        switch self {
        case .all:
            return "photo.on.rectangle"
        case .notUploaded:
            return "icloud.slash"
        case .favorites:
            return "heart.fill"
        case .album:
            return "rectangle.stack"
        }
    }
}

enum PhotoGridProcessingStage: Equatable {
    case syncingServer
    case readingPhotoLibrary
    case preparingComparison
    case analyzing(current: Int, total: Int)
    case checking(current: Int, total: Int)
    case defaultStatus

    var showsDedicatedScreen: Bool {
        switch self {
        case .syncingServer, .readingPhotoLibrary, .preparingComparison, .defaultStatus:
            return true
        case .analyzing, .checking:
            return false
        }
    }

    static func resolve(
        statusMessage: String,
        processed: Int,
        total: Int,
        isSyncing: Bool,
        foregroundWorkPreparing: Bool
    ) -> Self {
        if isSyncing {
            return .syncingServer
        }
        if foregroundWorkPreparing {
            return .readingPhotoLibrary
        }
        // Once the run size is known, show it even before the first item
        // finishes: the first iCloud original can take minutes to download.
        if statusMessage.contains("分析") || statusMessage.contains("Analyzing") {
            return total > 0
                ? .analyzing(current: processed, total: total)
                : .preparingComparison
        }
        if statusMessage.contains("確認") || statusMessage.contains("Checking") {
            return total > 0
                ? .checking(current: processed, total: total)
                : .checking(current: 0, total: 0)
        }
        if statusMessage.contains("準備") || statusMessage.contains("Preparing") {
            return .preparingComparison
        }
        return .defaultStatus
    }
}

/// Keeps the compact processing strip from flashing for reconciliations that
/// finish without work (e.g. iCloud thumbnail downloads reported as updates).
enum PhotoGridProcessingStripPolicy {
    static let revealDelay: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(800)
    // Bridges the short idle gap between back-to-back runs of genuine work.
    static let hideDelay: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(400)

    /// Follows `isProcessing` once a change has lasted. Timed outside of SwiftUI,
    /// which drops changes that repeat within one frame: the strip then stayed.
    static func smoothed(_ isProcessing: some Publisher<Bool, Never>) -> some Publisher<Bool, Never> {
        isProcessing
            .removeDuplicates()
            .map { Just($0).delay(for: $0 ? revealDelay : hideDelay, scheduler: DispatchQueue.main) }
            .switchToLatest()
            .removeDuplicates()
    }

    static func isVisible(isRevealed: Bool, baselineInProgress: Bool) -> Bool {
        isRevealed && !baselineInProgress
    }
}

/// Observes the replay count on its own so updates redraw only this text.
private struct ReplayProgressText: View {
    @ObservedObject var progress: ForegroundReplayProgress

    var body: some View {
        Text(progress.changesRead > 0
            ? L10n.PhotoGrid.processingReadingChanges(progress.changesRead)
            : L10n.PhotoGrid.processingReadingPhotoLibrary)
    }
}

/// Title of the scrolled grid. Kept out of `PhotoGridView`'s own state: a new date
/// with every scrolled row would re-evaluate it and rebind all visible cells.
private final class GridTitleState: ObservableObject {
    @Published var visibleDate = ""
    @Published var isScrolledPastTop = false
}

private struct GridTitle: View {
    @ObservedObject var state: GridTitleState
    /// Replaces the date while selecting.
    let selectionTitle: String?

    var body: some View {
        Text(selectionTitle ?? (state.isScrolledPastTop && !state.visibleDate.isEmpty
            ? state.visibleDate : L10n.PhotoGrid.title))
            .font(.headline)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Scrubber

/// Where the grid is scrolled to. Kept apart from the title, because it changes
/// with every frame.
private final class GridScrubberState: ObservableObject {
    /// 0 at the newest photo, 1 at the oldest.
    @Published var position: CGFloat = 0 {
        didSet { if position != oldValue { monthTarget = nil } }
    }
    /// Photo gone to by month. It counts until the grid moves or shows other photos.
    var monthTarget: (item: Int, displayCount: Int)?
    @Published var month = ""
    /// Exists while the handle is dragged.
    var passedPhotos: PassedPhotos?
    var isDragging: Bool { passedPhotos != nil }
    @Published private(set) var isVisible = false
    private var hiding: DispatchWorkItem?

    func show() {
        hiding?.cancel()
        isVisible = true
    }

    func hideSoon() {
        hiding?.cancel()
        let hiding = DispatchWorkItem { [weak self] in self?.isVisible = false }
        self.hiding = hiding
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: hiding)
    }
}

/// Reads the photos the grid flies past. The grid's own fetch would keep them all in
/// memory, which is the whole library after dragging the scrubber for a while.
private actor PassedPhotos {
    private var library: PHFetchResult<PHAsset>?
    /// PhotoKit loads 200 photos at a time.
    private var loadedGroups = Set<Int>()

    /// The capture date at `position` and the previews at `items`.
    func read(_ timeline: LibraryTimeline, dateAt position: Int, previewsAt items: [Int]) -> (Date, [UIImage?]) {
        var timeline = timeline
        var groups = loadedGroups
        defer { loadedGroups = groups }
        if !timeline.isFiltered {
            if groups.count >= 100 {
                library = nil
                groups = []
            }
            let library = library ?? PhotoLibraryManager.temporaryLibraryFetch()
            self.library = library
            timeline = timeline.reading(from: library) { groups.insert($0 / 200) }
        }
        return (timeline.date(at: position), items.map { timeline.photo(at: $0).flatMap(ThumbnailCache.preview) })
    }
}

/// Handle at the right edge that moves through the whole library and shows the
/// month. It appears while the grid scrolls.
private struct GridScrubber: View {
    @ObservedObject var state: GridScrubberState
    let onScrub: (CGFloat) -> Void
    let onAdjust: (AccessibilityAdjustmentDirection) -> Void

    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverEnabled
    /// Reset by SwiftUI even when the system cancels the gesture.
    @GestureState private var isDragging = false
    /// Position of the grid when the drag began.
    @State private var dragStart: CGFloat?

    private let handleSize: CGFloat = 48

    var body: some View {
        GeometryReader { geometry in
            let travel = max(1, geometry.size.height - handleSize)
            ZStack {
                if state.isVisible || isVoiceOverEnabled {
                    handle
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                                .updating($isDragging) { _, isDragging, _ in isDragging = true }
                                .onChanged { drag in
                                    let start = dragStart ?? state.position
                                    dragStart = start
                                    onScrub(min(max(start + drag.translation.height / travel, 0), 1))
                                }
                        )
                        .offset(y: state.position * travel)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .animation(.easeOut(duration: 0.2), value: state.isVisible)
        }
        .onChange(of: isDragging) { _, isDragging in
            state.passedPhotos = isDragging ? PassedPhotos() : nil
            if isDragging {
                state.show()
            } else {
                dragStart = nil
                state.hideSoon()
            }
        }
        .sensoryFeedback(.selection, trigger: state.month) { _, _ in isDragging }
    }

    private var handle: some View {
        VStack(spacing: 5) {
            Image(systemName: "chevron.up")
            Image(systemName: "chevron.down")
        }
        .font(.system(size: 8, weight: .heavy))
        .offset(x: -4)
        .frame(width: handleSize, height: handleSize)
        .floatingCapsule()
        // Only the drawing reaches beyond the edge, the touch area does not.
        .offset(x: 20)
        .overlay(alignment: .trailing) { monthLabel }
        .contentShape(Rectangle())
        .accessibilityElement()
        .accessibilityLabel(L10n.PhotoGrid.goToDate)
        .accessibilityValue(state.month)
        .accessibilityAdjustableAction(onAdjust)
    }

    private var monthLabel: some View {
        ZStack {
            if isDragging {
                Text(state.month)
                    .font(.headline)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .floatingCapsule()
                    .transition(.opacity)
            }
        }
        .fixedSize()
        .padding(.trailing, handleSize + 12)
        .animation(.easeOut(duration: 0.15), value: isDragging)
    }
}

// MARK: - Drag Selection State

private final class DragSelectionState: ObservableObject {
    var anchorIndex: Int?
    var currentIndex: Int?
    /// Selection snapshot at drag start, used to restore items outside the drag range.
    var baseSelection: Set<String> = []
    var isDeselecting: Bool = false

    func reset() {
        anchorIndex = nil
        currentIndex = nil
        baseSelection.removeAll()
        isDeselecting = false
    }
}

// MARK: - Drag-to-Select Gesture

/// A horizontal pan on the grid's collection view for drag-to-select.
/// Disables scrolling while active and auto-scrolls near the edges.
private final class DragSelectionGesture: NSObject, UIGestureRecognizerDelegate {
    var isEnabled = false
    var onBegan: ((Int) -> Void)?
    var onChanged: ((Int) -> Void)?
    var onEnded: (() -> Void)?

    private weak var collectionView: UICollectionView?
    private var pan: UIPanGestureRecognizer?

    private var displayLink: CADisplayLink?
    private var autoScrollSpeed: CGFloat = 0
    private let edgeInset: CGFloat = 60
    private let maxScrollSpeed: CGFloat = 800

    deinit {
        displayLink?.invalidate()
    }

    func install(on collectionView: UICollectionView) {
        let gesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        gesture.delegate = self
        collectionView.addGestureRecognizer(gesture)
        pan = gesture
        self.collectionView = collectionView
    }

    private func item(at point: CGPoint) -> Int? {
        collectionView?.indexPathForItem(at: point)?.item
    }

    private func startAutoScroll() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(autoScrollTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopAutoScroll() {
        displayLink?.invalidate()
        displayLink = nil
        autoScrollSpeed = 0
    }

    /// `pt` is in the scroll view's frame coordinate space.
    private func updateAutoScroll(frameRelativeTouch pt: CGPoint) {
        guard let scrollView = collectionView else { return }
        let frameHeight = scrollView.frame.height

        if pt.y < edgeInset {
            let ratio = min(1, max(0, (edgeInset - pt.y) / edgeInset))
            autoScrollSpeed = -maxScrollSpeed * ratio
            startAutoScroll()
        } else if pt.y > frameHeight - edgeInset {
            let ratio = min(1, max(0, (pt.y - (frameHeight - edgeInset)) / edgeInset))
            autoScrollSpeed = maxScrollSpeed * ratio
            startAutoScroll()
        } else {
            stopAutoScroll()
        }
    }

    @objc private func autoScrollTick(_ link: CADisplayLink) {
        guard let scrollView = collectionView,
              let gesture = pan,
              gesture.state == .changed || gesture.state == .began else {
            stopAutoScroll()
            return
        }

        let dt = CGFloat(link.targetTimestamp - link.timestamp)
        var offset = scrollView.contentOffset
        let inset = scrollView.adjustedContentInset

        offset.y += autoScrollSpeed * dt
        let minY = -inset.top
        let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom)
        offset.y = min(max(offset.y, minY), maxY)
        scrollView.contentOffset = offset

        if let index = item(at: gesture.location(in: scrollView)) {
            onChanged?(index)
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard isEnabled, let scrollView = collectionView else { return }
        let loc = gesture.location(in: scrollView)

        switch gesture.state {
        case .began:
            // Disable only the scroll pan: toggling isScrollEnabled left the
            // iOS 26 scroll edge effect opaque until the next real scroll.
            scrollView.panGestureRecognizer.isEnabled = false
            if let index = item(at: loc) { onBegan?(index) }
        case .changed:
            if let index = item(at: loc) { onChanged?(index) }
            let touchRelative = CGPoint(x: loc.x, y: loc.y - scrollView.contentOffset.y)
            updateAutoScroll(frameRelativeTouch: touchRelative)
        case .ended, .cancelled, .failed:
            stopAutoScroll()
            scrollView.panGestureRecognizer.isEnabled = true
            onEnded?()
        default:
            break
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard isEnabled else { return false }
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let view = pan.view else { return false }
        let vel = pan.velocity(in: view)
        return abs(vel.x) > abs(vel.y)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

// MARK: - Photo Grid Collection View

enum PhotoGridMetrics {
    /// Three columns on a portrait iPhone; wider layouts add columns instead of
    /// stretching the cells.
    static func columnCount(forWidth width: CGFloat) -> Int {
        max(3, Int(width / 130))
    }
}

/// Square cells whose column count and size follow the current width.
private final class SquareGridLayout: UICollectionViewFlowLayout {
    let spacing: CGFloat
    let horizontalPadding: CGFloat

    init(spacing: CGFloat, horizontalPadding: CGFloat) {
        self.spacing = spacing
        self.horizontalPadding = horizontalPadding
        super.init()
        minimumInteritemSpacing = spacing
        minimumLineSpacing = spacing
        sectionInset = UIEdgeInsets(top: 0, left: horizontalPadding, bottom: 0, right: horizontalPadding)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func prepare() {
        if let collectionView {
            let columnCount = PhotoGridMetrics.columnCount(forWidth: collectionView.bounds.width)
            let usable = collectionView.bounds.width - horizontalPadding * 2 - spacing * CGFloat(columnCount - 1)
            let scale = collectionView.traitCollection.displayScale
            // Round down to whole pixels so rounding never wraps the last column.
            let side = max(1, floor(usable / CGFloat(columnCount) * scale) / scale)
            itemSize = CGSize(width: side, height: side)
        }
        super.prepare()
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != collectionView?.bounds.width
    }
}

extension UIScrollView {
    var scrollableHeight: CGFloat {
        contentSize.height + adjustedContentInset.top + adjustedContentInset.bottom - bounds.height
    }

    /// 0 at the top, 1 at the bottom. Setting it also stops a running deceleration.
    var scrollPosition: CGFloat {
        get {
            guard scrollableHeight > 0 else { return 0 }
            return min(max((contentOffset.y + adjustedContentInset.top) / scrollableHeight, 0), 1)
        }
        set {
            guard scrollableHeight > 0 else { return }
            setContentOffset(CGPoint(x: 0, y: newValue * scrollableHeight - adjustedContentInset.top), animated: false)
        }
    }
}

private extension UICollectionView {
    /// Taken from the layout: iPad keeps the cell with keyboard focus among the
    /// visible ones even after it was scrolled away.
    var firstIndexPathOnScreen: IndexPath? {
        // Higher than the gap between two rows.
        let top = CGRect(x: bounds.minX, y: bounds.minY + adjustedContentInset.top, width: bounds.width, height: 4)
        return collectionViewLayout.layoutAttributesForElements(in: top)?.map(\.indexPath).min()
    }
}

/// Tells the viewer where a photo's grid cell is on screen.
final class GridCellLocator {
    fileprivate weak var collectionView: UICollectionView?

    var firstVisibleItem: Int? { collectionView?.firstIndexPathOnScreen?.item }

    /// Scrolls the covered grid to a photo reached by swiping. Called only when the
    /// grid is about to show, because doing it for every page dropped frames.
    func reveal(item: Int) {
        guard let collectionView, item >= 0, item < collectionView.numberOfItems(inSection: 0) else { return }
        let indexPath = IndexPath(item: item, section: 0)
        let visibleArea = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        guard let center = collectionView.layoutAttributesForItem(at: indexPath)?.center,
              !visibleArea.contains(center) else { return }
        collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
        collectionView.layoutIfNeeded()
    }

    /// See `UIScrollView.scrollPosition`.
    var position: CGFloat {
        get { collectionView?.scrollPosition ?? 0 }
        set { collectionView?.scrollPosition = newValue }
    }

    /// Scrolls the row of a photo to the top of the grid.
    func scrollToTop(item: Int) {
        guard let collectionView, item >= 0, item < collectionView.numberOfItems(inSection: 0) else { return }
        collectionView.scrollToItem(at: IndexPath(item: item, section: 0), at: .top, animated: false)
    }

    /// Cell frame in window coordinates, or nil when it is scrolled out of view.
    func frame(ofItem item: Int) -> CGRect? {
        guard let collectionView, item >= 0, item < collectionView.numberOfItems(inSection: 0),
              let frame = collectionView.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame,
              collectionView.bounds.intersects(frame) else { return nil }
        return collectionView.convert(frame, to: nil)
    }
}

/// UIKit grid with reused cells. LazyVGrid kept every scrolled-past cell's
/// view graph alive, so memory grew with scroll distance on large libraries.
private struct PhotoGridCollectionView<Cell: View>: UIViewRepresentable {
    let timeline: LibraryTimeline
    /// Changes when the grid must return to the top (filter change, manual refresh).
    let resetToken: UUID
    let locator: GridCellLocator
    let scrubber: GridScrubberState
    let isSelectionMode: Bool
    let spacing: CGFloat
    let horizontalPadding: CGFloat
    let cell: (Int) -> Cell
    let onCellHidden: () -> Void
    /// Date of the first photo on screen, while the scrubber moves.
    let onDateRead: (Date) -> Void
    let onScrolledPastTopChanged: (Bool) -> Void
    let onRefresh: () async -> Void
    let onDragBegan: (Int) -> Void
    let onDragChanged: (Int) -> Void
    let onDragEnded: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UICollectionView {
        let layout = SquareGridLayout(spacing: spacing, horizontalPadding: horizontalPadding)
        let collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        // The scrubber shows the position.
        collectionView.showsVerticalScrollIndicator = false
        collectionView.register(PhotoGridCell.self, forCellWithReuseIdentifier: Coordinator.reuseIdentifier)
        collectionView.dataSource = context.coordinator
        collectionView.delegate = context.coordinator

        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(context.coordinator, action: #selector(Coordinator.handleRefresh(_:)), for: .valueChanged)
        collectionView.refreshControl = refreshControl

        locator.collectionView = collectionView
        context.coordinator.dragSelection.install(on: collectionView)
        context.coordinator.applyDragHandlers()
        return collectionView
    }

    func updateUIView(_ collectionView: UICollectionView, context: Context) {
        let coordinator = context.coordinator
        let previous = coordinator.parent
        coordinator.parent = self
        coordinator.publishPosition(of: collectionView)
        coordinator.inputsVersion &+= 1
        coordinator.applyDragHandlers()

        if resetToken != previous.resetToken {
            collectionView.reloadData()
            // A pull-to-refresh is already at the top; moving the offset under
            // the active refresh control makes its animation stutter.
            if collectionView.refreshControl?.isRefreshing != true {
                collectionView.layoutIfNeeded()
                collectionView.setContentOffset(
                    CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: false
                )
            }
        } else if timeline.count != previous.timeline.count {
            coordinator.reload(collectionView, replacing: previous.timeline)
        } else {
            coordinator.rebindVisibleCells(in: collectionView)
        }
    }

    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
        static var reuseIdentifier: String { "PhotoGridCell" }

        var parent: PhotoGridCollectionView
        let dragSelection = DragSelectionGesture()
        private var isScrolledPastTop = false
        private var isUpdatingPassedCells = false
        private var isHiddenCellReported = false
        private var isScrollingToTop = false
        /// The grid flies past more photos than it can show.
        private var isPassingPhotos: Bool { isScrollingToTop || parent.scrubber.isDragging }
        /// Bumped on every SwiftUI update; cells record the version they were built from.
        var inputsVersion = 0

        init(parent: PhotoGridCollectionView) {
            self.parent = parent
        }

        func applyDragHandlers() {
            dragSelection.isEnabled = parent.isSelectionMode
            dragSelection.onBegan = parent.onDragBegan
            dragSelection.onChanged = parent.onDragChanged
            dragSelection.onEnded = parent.onDragEnded
        }

        func configure(_ cell: PhotoGridCell, item: Int) {
            // Identity per item gives each reuse fresh SwiftUI state and lifecycle.
            cell.contentConfiguration = UIHostingConfiguration {
                parent.cell(item).id(item)
            }
            .margins(.all, 0)
            if cell.previewItem != item {
                cell.preview.image = nil
                cell.previewItem = nil
            }
            cell.backgroundColor = nil
            cell.passedSince = nil
            cell.configuredVersion = inputsVersion
        }

        /// Cells on screen that are passed too quickly to be built.
        private func passedCells(in collectionView: UICollectionView) -> [(item: Int, cell: PhotoGridCell)] {
            collectionView.indexPathsForVisibleItems.sorted().compactMap { indexPath in
                // Until its next layout the grid can still show photos that are gone.
                guard indexPath.item < parent.timeline.count,
                      let cell = collectionView.cellForItem(at: indexPath) as? PhotoGridCell,
                      cell.passedSince != nil else { return nil }
                return (indexPath.item, cell)
            }
        }

        private func updatePassedCells(in collectionView: UICollectionView) {
            guard !isUpdatingPassedCells else { return }
            isUpdatingPassedCells = true
            let photos = parent.scrubber.passedPhotos ?? PassedPhotos()
            Task { @MainActor in
                while await updateNextPassedCells(in: collectionView, from: photos) {}
                isUpdatingPassedCells = false
                parent.onCellHidden()
            }
        }

        /// Shows the date and the previews, and builds one row once the grid rests on
        /// it. False when no passed cell is left.
        private func updateNextPassedCells(in collectionView: UICollectionView, from photos: PassedPhotos) async -> Bool {
            let passed = passedCells(in: collectionView)
            let timeline = parent.timeline
            guard !passed.isEmpty, let first = collectionView.firstIndexPathOnScreen?.item,
                  first < timeline.count else { return false }
            let rested = CACurrentMediaTime() - 0.06
            let row = passed.filter { $0.cell.passedSince ?? rested < rested }.map(\.item)
                .prefix(PhotoGridMetrics.columnCount(forWidth: collectionView.bounds.width))
            let missing = passed.filter { $0.cell.previewItem != $0.item }.map(\.item)
            // Reading photos for the first time waits for the photo library's process.
            let (date, previews) = await photos.read(timeline, dateAt: first, previewsAt: missing)
            parent.onDateRead(date)

            // When the grid has moved on, its cells show the photos it just passed.
            let current = passedCells(in: collectionView)
            for (target, (item, preview)) in zip(current.filter { $0.cell.previewItem != $0.item }, zip(missing, previews)) {
                target.cell.preview.image = preview
                target.cell.previewItem = item
            }
            for (item, cell) in current where row.contains(item) { configure(cell, item: item) }
            if row.isEmpty, missing.isEmpty { try? await Task.sleep(for: .milliseconds(16)) }
            return true
        }

        /// Server photos arrive while the user may already be scrolling; those
        /// inserted above must not push away what is on screen.
        func reload(_ collectionView: UICollectionView, replacing previous: LibraryTimeline) {
            let layout = collectionView.collectionViewLayout
            guard isScrolledPastTop, previous.localCount == parent.timeline.localCount,
                  let first = collectionView.firstIndexPathOnScreen, first.item < previous.count,
                  let oldFrame = layout.layoutAttributesForItem(at: first)?.frame,
                  let position = parent.timeline.position(of: previous[first.item]) else {
                collectionView.reloadData()
                return
            }
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            guard let newFrame = layout.layoutAttributesForItem(at: IndexPath(item: position, section: 0))?.frame,
                  newFrame.minY != oldFrame.minY else { return }
            collectionView.contentOffset.y += newFrame.minY - oldFrame.minY
        }

        /// Rebinds visible cells to the latest SwiftUI inputs; cell views react to
        /// index/refresh changes themselves. Prefetched off-screen cells are rebound
        /// in willDisplay.
        func rebindVisibleCells(in collectionView: UICollectionView) {
            for indexPath in collectionView.indexPathsForVisibleItems {
                if let cell = collectionView.cellForItem(at: indexPath) as? PhotoGridCell,
                   cell.passedSince == nil, cell.configuredVersion != inputsVersion {
                    configure(cell, item: indexPath.item)
                }
            }
        }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            parent.timeline.count
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: Self.reuseIdentifier, for: indexPath)
            if let cell = cell as? PhotoGridCell {
                // Building a screen of cells for every movement of the scrubber took
                // longer than a frame.
                if isPassingPhotos {
                    cell.contentConfiguration = nil
                    cell.backgroundColor = .secondarySystemFill
                    cell.passedSince = CACurrentMediaTime()
                } else {
                    configure(cell, item: indexPath.item)
                }
            }
            return cell
        }

        func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            // Cell prefetching can configure a cell before a later update changed its inputs.
            guard let cell = cell as? PhotoGridCell else { return }
            if cell.passedSince != nil, isPassingPhotos {
                updatePassedCells(in: collectionView)
            } else if cell.passedSince != nil || cell.configuredVersion != inputsVersion {
                configure(cell, item: indexPath.item)
            }
        }

        func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            guard !isHiddenCellReported else { return }
            isHiddenCellReported = true
            // A reload hides cells during a SwiftUI update, which must not publish changes.
            DispatchQueue.main.async { [self] in
                isHiddenCellReported = false
                if !isUpdatingPassedCells { parent.onCellHidden() }
            }
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isScrollingToTop = false
            if scrollView.scrollableHeight > 0 { parent.scrubber.show() }
        }

        func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
            isScrollingToTop = true
            return true
        }

        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
            isScrollingToTop = false
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate: Bool) {
            if !willDecelerate { parent.scrubber.hideSoon() }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            parent.scrubber.hideSoon()
        }

        /// A filter change or a rotation moves the grid during a SwiftUI update,
        /// which must not publish changes.
        func publishPosition(of scrollView: UIScrollView) {
            DispatchQueue.main.async { [self] in
                let position = scrollView.scrollPosition
                if position != parent.scrubber.position { parent.scrubber.position = position }
                let isPast = scrollView.contentOffset.y + scrollView.adjustedContentInset.top > 0
                guard isPast != isScrolledPastTop else { return }
                isScrolledPastTop = isPast
                parent.onScrolledPastTopChanged(isPast)
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            publishPosition(of: scrollView)
        }

        @objc func handleRefresh(_ sender: UIRefreshControl) {
            Task { @MainActor in
                await parent.onRefresh()
                sender.endRefreshing()
            }
        }
    }
}

private final class PhotoGridCell: UICollectionViewCell {
    var configuredVersion = -1
    /// Nil once the cell is built.
    var passedSince: CFTimeInterval?
    let preview = UIImageView()
    /// Position of the photo in `preview`.
    var previewItem: Int?

    override init(frame: CGRect) {
        super.init(frame: frame)
        preview.contentMode = .scaleAspectFill
        preview.clipsToBounds = true
        backgroundView = preview
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

// MARK: - Date Formatting

@MainActor
private enum DateFormatting {
    static func formatSectionDate(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return L10n.PhotoGrid.sectionToday }
        if calendar.isDateInYesterday(date) { return L10n.PhotoGrid.sectionYesterday }

        var style = Date.FormatStyle.dateTime.month(.wide).day()
        if !calendar.isDate(date, equalTo: Date(), toGranularity: .year) { style = style.year() }
        return date.formatted(style.locale(LanguageManager.shared.locale))
    }

    static func formatMonth(_ date: Date) -> String {
        date.formatted(.dateTime.year().month(.wide).locale(LanguageManager.shared.locale))
    }
}

// MARK: - PhotoGridView

struct PhotoGridView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @EnvironmentObject var settingsManager: SettingsManager
    @EnvironmentObject var uploadManager: UploadManager
    @ObservedObject private var photoLibraryManager = PhotoLibraryManager.shared
    @ObservedObject private var hashManager = HashManager.shared

    @State private var selectedAssets: Set<String> = []
    @State private var isSelectionMode = false
    @State private var showingPermissionAlert = false
    @State private var showingUploadConfirmation = false
    @State private var hasAppeared = false
    @State private var lastReadGroup: Int?
    @State private var lastPrefetchedRange: Range<Int>?
    @State private var lastPrefetchedTargetSize: CGSize?
    /// At most 25 PhotoKit assets from the filtered display window.
    @State private var lastPrefetchedFilteredAssets: [PHAsset] = []
    @State private var isSyncing = false
    /// Why the server could not be reached; nil after a successful sync.
    @State private var syncProblem: String?
    /// iOS cuts the connections of a suspended app, which says nothing about the server.
    @State private var wasSuspendedWhileSyncing = false
    @State private var currentFilter: PhotoFilterOption = .all
    @State private var selectedAlbum: PhotoAlbumOption?
    @State private var albumChoices: [PhotoAlbumOption] = []
    @State private var albumSearch = ""
    @State private var isAlbumPickerPresented = false
    @State private var isLoadingAlbums = false
    @State private var foregroundWorkPreparing = false
    @State private var foregroundRefreshPending = false
    /// The last part of `foregroundWorkPreparing` after a long time without the
    /// app. The grid can be used meanwhile.
    @State private var isReadingOlderChanges = false
    @State private var isFilterLoading = false
    @State private var albumLoadTask: Task<Void, Never>?
    @State private var photoFilterTask: Task<Void, Never>?
    @State private var libraryRefreshTask: Task<Void, Never>?
    @State private var photoFilterVersion = 0
    
    @State private var filteredIndices: [Int] = []
    /// Order of the favorites and album filters; replaced together with `filteredIndices`.
    @State private var filteredTimeline = LibraryTimeline()
    /// Keep indexed fetch ownership out of State's saved value history. Existing
    /// index/generation state and refreshToken publish replacements together.
    @State private var fetchStorage = PhotoGridFetchStorage<FilteredPhotos>()
    private var filteredPhotos: FilteredPhotos? {
        get { fetchStorage.filtered }
        nonmutating set { fetchStorage.filtered = newValue }
    }
    @State private var filteredIndicesGeneration: Int?
    /// Retain the last not-uploaded indices together with their owning fetch
    /// so switching filters never shows a false zero while rebuilding.
    @State private var cachedNotUploadedIndices: [Int] = []
    private var cachedNotUploadedPhotos: FilteredPhotos? {
        get { fetchStorage.cachedNotUploaded }
        nonmutating set { fetchStorage.cachedNotUploaded = newValue }
    }
    @State private var cachedNotUploadedGeneration: Int?
    /// nil means the full, matching-generation count is not yet trustworthy.
    @State private var cachedNotUploadedCount: Int?
    /// Index generation the last count recompute started from. iCloud thumbnail
    /// downloads during scrolling publish a PhotoKit change every few hundred ms
    /// without moving positions; recounting the library for each one burned
    /// seconds of CPU after every scroll.
    @State private var countedIndexGeneration: Int?
    @State private var waitingForPostUploadRefresh = false
    @State private var countRefreshTask: Task<Void, Never>?
    @State private var recomputeTask: Task<Void, Never>?
    @State private var countComputeVersion: Int = 0
    @State private var syncStatusGeneration = 0
    @State private var isSelectingAll = false
    @State private var selectionTask: Task<Void, Never>?
    
    @State private var refreshToken: UUID = UUID()
    /// Reset scroll/grid identity only for deliberate filter changes or
    /// pull-to-refresh, not for every PhotoKit or sync status refresh.
    @State private var gridResetToken: UUID = UUID()
    @State private var processingTask: Task<Void, Never>?
    @State private var selectedPhotoIndex: Int = 0
    @State private var showingPhotoDetail = false
    @State private var photoDetailIndexGeneration: Int?
    @State private var cellLocator = GridCellLocator()
    
    @StateObject private var dragState = DragSelectionState()
    @State private var gridContainerWidth: CGFloat = 0
    
    private static let gridSpacing: CGFloat = 2
    private static let gridHorizontalPadding: CGFloat = 1
    
    private let prefetchBuffer = 12

    /// Point side of one square cell; nil until the container is measured.
    private var gridCellSide: CGFloat? {
        guard gridContainerWidth > 0 else { return nil }
        let columnCount = CGFloat(PhotoGridMetrics.columnCount(forWidth: gridContainerWidth))
        let usable = gridContainerWidth - Self.gridHorizontalPadding * 2 - (columnCount - 1) * Self.gridSpacing
        return max(1, usable / columnCount)
    }

    /// One pixel size for the uniform grid, used by both visible
    /// thumbnail requests and PhotoKit preheating/cancellation.
    private var thumbnailTargetSize: CGSize {
        guard let gridCellSide else { return ThumbnailCache.defaultTargetSize }
        return ThumbnailCache.targetSize(forGridCellWidth: gridCellSide, displayScale: displayScale)
    }
    
    private var displayCount: Int { timeline.count }

    private var timeline: LibraryTimeline {
        if currentFilter == .all { return photoLibraryManager.timeline }
        // During PhotoKit refreshes, display the last *valid* snapshot rather
        // than presenting a false empty gallery for several seconds.
        guard let filteredPhotos else { return LibraryTimeline() }
        return currentFilter == .notUploaded
            ? LibraryTimeline(photos: filteredPhotos, serverAssets: []) : filteredTimeline
    }

    /// The photos at `indices` of the current library, whose identifiers must be known.
    private func photos(at indices: [Int]) -> FilteredPhotos? {
        guard let library = photoLibraryManager.fetchResult else { return nil }
        // Cells on screen lose their photo together with the object they read it from.
        for photos in [filteredPhotos, cachedNotUploadedPhotos].compactMap({ $0 })
        where photos.library === library && photos.indices == indices {
            return photos
        }
        return FilteredPhotos(
            library: library, indices: indices, identifiers: photoLibraryManager.orderedLocalIdentifiers
        )
    }

    /// A background PhotoKit refresh does not invalidate the old, retained
    /// filtered fetch. Users can still select its visible assets by identifier.
    /// Limited Photos users still need a functioning filtered gallery.
    /// Only the count requires a full-access inventory.
    /// Never store or log this value. It only scopes the in-memory snapshot.
    private var statusDestinationIdentity: String {
        settingsManager.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            + "|" + settingsManager.apiKey
    }

    private var canBuildNotUploadedFilter: Bool {
        PhotoLibraryStatusCount.canBuildNotUploadedFilter(
            hasLoadedStatusSnapshot: hashManager.hasLoadedSyncStatusCache,
            hasPhotoLibraryFetch: photoLibraryManager.fetchResult != nil,
            isPhotoLibraryLoading: photoLibraryManager.isLoading
        )
    }

    private var canPresentNotUploadedCount: Bool {
        !waitingForPostUploadRefresh && PhotoLibraryStatusCount.canPresentCount(
            statusCacheReady: hashManager.isSyncStatusCacheReady,
            inventoryUpToDate: photoLibraryManager.isInventoryReconciled,
            isServerSyncing: isSyncing,
            isHashProcessing: hashManager.isProcessing,
            isUploading: uploadManager.isUploading,
            hasFullPhotoAccess: photoLibraryManager.authorizationStatus == .authorized,
            hasPhotoLibraryFetch: photoLibraryManager.fetchResult != nil,
            isPhotoLibraryLoading: photoLibraryManager.isLoading
        )
    }

    private var canSelectDisplayedPhotos: Bool {
        timeline.localCount > 0 && (currentFilter == .all || filteredPhotos != nil)
    }

    private var visibleAlbumChoices: [PhotoAlbumOption] {
        guard !albumSearch.isEmpty else { return albumChoices }
        return albumChoices.filter { $0.title.localizedCaseInsensitiveContains(albumSearch) }
    }

    private var isTabBarHidden: Bool {
        showingPhotoDetail || isSelectionMode
    }

    var body: some View {
        ZStack {
            NavigationView {
                Group {
                    if photoLibraryManager.authorizationStatus == .authorized ||
                       photoLibraryManager.authorizationStatus == .limited {
                        photoGridContent
                    } else if photoLibraryManager.authorizationStatus == .notDetermined {
                        requestPermissionView
                    } else {
                        deniedPermissionView
                    }
                }
                .navigationTitle(L10n.PhotoGrid.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        GridTitle(state: titleState, selectionTitle: selectionTitle)
                    }
                    ToolbarItem(placement: .navigationBarLeading) {
                        if isSelectionMode {
                            Button(L10n.PhotoGrid.cancel) {
                                selectionTask?.cancel()
                                selectionTask = nil
                                isSelectingAll = false
                                isSelectionMode = false
                                selectedAssets.removeAll()
                                dragState.reset()
                            }
                        } else {
                            // Keep this navigation item dedicated to filtering:
                            // processing labels are drawn on a separate content
                            // row so they can never compress or cover the menu.
                            filterMenuButton
                        }
                    }
                    
                    ToolbarItem(placement: .navigationBarTrailing) {
                        if !isSelectionMode {
                            Button(L10n.PhotoGrid.select) {
                                isSelectionMode = true
                            }
                            .disabled(!canSelectDisplayedPhotos)
                        }
                    }

                    if isSelectionMode {
                        ToolbarItem(placement: .bottomBar) {
                            Button(L10n.PhotoGrid.selectAllNotUploaded) {
                                collectNotUploaded(thenUpload: false)
                            }
                            .disabled(hashManager.isProcessing || isSelectingAll || !canSelectDisplayedPhotos)
                        }
                        ToolbarItem(placement: .bottomBar) { Spacer() }
                        uploadToolbarItem
                    }
                }
                .alert(L10n.PhotoGrid.confirmTitle, isPresented: $showingUploadConfirmation) {
                    Button(L10n.PhotoGrid.confirmCancel, role: .cancel) { }
                    Button(L10n.PhotoGrid.confirmUpload) {
                        collectNotUploaded(thenUpload: true)
                    }
                } message: {
                    Text(L10n.PhotoGrid.confirmMessage(displayCount))
                }
            }
            .navigationViewStyle(.stack)
            .sheet(isPresented: $isAlbumPickerPresented) {
                albumPickerSheet
            }
            .toolbar(isTabBarHidden ? .hidden : .visible, for: .tabBar)
            .animation(.easeInOut(duration: 0.2), value: isTabBarHidden)
            
            if showingPhotoDetail && displayCount > 0 {
                PhotoDetailView(
                    photoLibraryManager: photoLibraryManager,
                    displayIndices: currentFilter == .all ? nil : filteredIndices,
                    displayTimeline: currentFilter == .all ? nil : timeline,
                    displayIndexGeneration: photoDetailIndexGeneration,
                    initialIndex: selectedPhotoIndex,
                    thumbnailTargetSize: thumbnailTargetSize,
                    cellLocator: cellLocator,
                    isPresented: $showingPhotoDetail
                )
                .zIndex(1)
                .transition(.opacity)
            }

            processingScreen
        }
        .onAppear {
            hashManager.bindProvisionalSyncStatus(to: statusDestinationIdentity)
            if !hasAppeared {
                hasAppeared = true
                photoLibraryManager.requestAuthorization { status in
                    if status != .authorized && status != .limited {
                        hashManager.clearPreparingState()
                    }
                }
            }
            performAutoSync()
            scheduleCountRefresh()
            if currentFilter == .favorites || currentFilter == .album {
                refreshPhotoKitFilter()
            }
        }
        .onChange(of: settingsManager.serverURL) { _, _ in
            hashManager.bindProvisionalSyncStatus(to: statusDestinationIdentity)
            scheduleCountRefresh()
        }
        .onChange(of: settingsManager.apiKey) { _, _ in
            hashManager.bindProvisionalSyncStatus(to: statusDestinationIdentity)
            scheduleCountRefresh()
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            if newPhase == .active {
                // Photos permission can be changed in Settings while the
                // existing grid stays alive. Update the published gate first.
                photoLibraryManager.refreshAuthorizationStatus()
                performAutoSync()
                if currentFilter == .favorites || currentFilter == .album {
                    refreshPhotoKitFilter()
                }
            } else if newPhase == .background, isSyncing {
                wasSuspendedWhileSyncing = true
            }
        }
        .onReceive(NetworkReachability.shared.$isConnected.dropFirst().receive(on: RunLoop.main)) { isConnected in
            if isConnected, syncProblem != nil { performAutoSync() }
        }
        .onDisappear {
            selectionTask?.cancel()
            selectionTask = nil
            isSelectingAll = false
            countRefreshTask?.cancel()
            countRefreshTask = nil
            recomputeTask?.cancel()
            recomputeTask = nil
            processingTask?.cancel()
            processingTask = nil
            albumLoadTask?.cancel()
            photoFilterTask?.cancel()
            libraryRefreshTask?.cancel()
            stopPrefetching()
        }
        .onChange(of: showingPhotoDetail) { _, isShowing in
            // Photos uploaded in the viewer leave the grid once it is closed.
            if !isShowing, currentFilter == .notUploaded { recomputeCounts() }
        }
        .onChange(of: photoLibraryManager.assetCount) { oldValue, newValue in
            if newValue > 0 && oldValue == 0 {
                prefetchThumbnails(aroundDisplayIndex: 0)
            }
            // The last asset can disappear while its detail view is open.
            // Clear the presentation state even though the displayCount guard
            // has already removed PhotoDetailView from the hierarchy.
            if displayCount == 0 && showingPhotoDetail && currentFilter == .all {
                showingPhotoDetail = false
            }
        }
        .onChange(of: photoLibraryManager.isLoading) { oldValue, newValue in
            if oldValue == true && newValue == false {
                processingTask?.cancel()
                processingTask = Task(priority: .background) {
                    if Task.isCancelled { return }

                    await MainActor.run {
                        guard !Task.isCancelled, !photoLibraryManager.isLoading else { return }
                        recomputeCounts()
                    }
                }

                // performAutoSync() on first appear can race ahead of the initial
                // asset fetch and no-op in startBackgroundProcessing() because
                // assetCount was still 0. Retry now that assets have loaded so
                // upload-status icons populate without requiring a manual refresh.
                startBackgroundProcessing()
            }
        }
        .onChange(of: uploadManager.isUploading) { _, isUploading in
            cachedNotUploadedCount = nil
            recomputeTask?.cancel()
            countComputeVersion &+= 1
            if isUploading { waitingForPostUploadRefresh = true }
        }
        // Reading the server's list marks uploaded photos as unchecked. Without
        // another check they would lose their badge until the app is opened again.
        .onReceive(uploadManager.$finishedRuns.dropFirst().receive(on: RunLoop.main)) { _ in
            waitingForPostUploadRefresh = false
            startBackgroundProcessing()
        }
        .onChange(of: isSyncing) { _, syncing in
            if syncing {
                cachedNotUploadedCount = nil
                recomputeTask?.cancel()
                countComputeVersion &+= 1
            } else {
                scheduleCountRefresh()
            }
        }
        // Not onChange(of:): a run that ends while another one starts within the
        // same frame was missed, and with it the work below.
        .onReceive(hashManager.$isProcessing.dropFirst().receive(on: DispatchQueue.main)) { isProcessing in
            if isProcessing {
                cachedNotUploadedCount = nil
                recomputeTask?.cancel()
                countComputeVersion &+= 1
                // Pause only PhotoKit preheating. Do not clear visible cache or
                // cancel existing image requests (the PR #90 spinner regression).
                stopPrefetching()
            } else {
                scheduleCountRefresh()
                photoLibraryManager.refreshServerAssets()
                syncPendingICloudIds()
                if foregroundRefreshPending {
                    foregroundRefreshPending = false
                    startBackgroundProcessing()
                }
            }
        }
        // The count must track the same source as the per-photo icons
        // (syncStatusCache). finishProcessing() flips isProcessing before the
        // authoritative DB reload lands, so reacting to the cache replacement
        // ensures the count converges to the final state instead of a
        // mid-flight snapshot. Hash-phase per-asset transitions never change
        // uploaded membership, so only count-affecting changes are observed.
        // Use onReceive, not onChange(of:): onChange only fires when SwiftUI's
        // diff sees a new value during body re-eval, which can be skipped.
        .onReceive(hashManager.$countAffectingStatusGeneration.receive(on: RunLoop.main)) { _ in
            cachedNotUploadedCount = nil
            syncStatusGeneration &+= 1
            scheduleCountRefresh()
            if !hashManager.isProcessing && !uploadManager.isUploading {
                photoLibraryManager.refreshServerAssets()
            }
        }
        .onReceive(photoLibraryManager.$serverAssets.dropFirst().receive(on: RunLoop.main)) { _ in
            if currentFilter == .favorites { refreshPhotoKitFilter() }
        }
        .onReceive(hashManager.$isSyncStatusCacheReady.receive(on: RunLoop.main)) { _ in
            scheduleCountRefresh()
        }
        .onReceive(hashManager.$hasLoadedSyncStatusCache.receive(on: RunLoop.main)) { loaded in
            if loaded && currentFilter == .notUploaded {
                // Resume building the filtered index as soon as the initial
                // SQLite snapshot becomes available, even during backfill.
                scheduleCountRefresh()
            }
        }
        .onReceive(photoLibraryManager.$assetFetchGeneration.receive(on: RunLoop.main)) { _ in
            if photoLibraryManager.assetIndexGeneration != countedIndexGeneration {
                cachedNotUploadedCount = nil
            }
            // A filtered index is a position within one particular PHFetchResult.
            // Invalidate it immediately when that fetch is replaced, before a
            // delayed identifier enumeration can publish its replacement.
            photoFilterTask?.cancel()
            photoFilterVersion += 1
            selectionTask?.cancel()
            isSelectingAll = false
            // A new PhotoKit fetch invalidates indices, not local identifiers.
            // Keep the user's in-progress selection while upload completion or
            // library edits trigger a refresh. Filter membership is reconciled
            // when the new identifier snapshot arrives.
            // Content-only changes (including iCloud download completion) keep
            // positions valid. Close filtered detail only when positions may
            // have changed; filter membership is checked after recomputation.
            if showingPhotoDetail && currentFilter != .all &&
               photoDetailIndexGeneration != photoLibraryManager.assetIndexGeneration {
                showingPhotoDetail = false
            }
            // Rebind valid positions to the latest assets without rebuilding
            // the visible list after each iCloud/content update.
            if fetchStorage.filteredIndexGeneration == photoLibraryManager.assetIndexGeneration,
               photoLibraryManager.orderedIdentifiersGeneration == photoLibraryManager.assetFetchGeneration {
                filteredPhotos = photos(at: filteredIndices)
                filteredIndicesGeneration = photoLibraryManager.assetFetchGeneration
                isFilterLoading = false
            } else {
                // Retain the previous snapshot while new positions are built.
                filteredIndicesGeneration = nil
                if currentFilter != .all { isFilterLoading = true }
            }
            // Old ranges refer to the previous fetch and were never stopped, so every
            // PhotoKit notification (iCloud thumbnail downloads arrive constantly while
            // scrolling) leaked a preheat window. Drop all preheats; visible cells
            // re-preheat their neighbors on the next appear.
            ThumbnailCache.shared.stopAllPrefetching()
            lastPrefetchedRange = nil
            lastPrefetchedFilteredAssets = []
            lastPrefetchedTargetSize = nil
            refreshToken = UUID()
        }
        .onReceive(photoLibraryManager.$orderedIdentifiersGeneration.receive(on: RunLoop.main)) { generation in
            // A fresh PhotoKit index snapshot is now usable for this generation.
            // Hash status may not change at the same time, so don't depend on
            // syncStatusCache notifications to republish the filtered gallery.
            guard let generation,
                  generation == photoLibraryManager.assetFetchGeneration else { return }
            if currentFilter == .notUploaded {
                recomputeCounts()
            } else if currentFilter == .favorites || currentFilter == .album {
                refreshPhotoKitFilter()
            }
        }
        .onReceive(photoLibraryManager.$inventoryChangeRevision.receive(on: RunLoop.main)) { revision in
            guard revision > 0 else { return }
            cachedNotUploadedCount = nil
            recomputeTask?.cancel()
            countComputeVersion &+= 1
            // Reconcile PhotoKit's journal and adjustment versions before publishing a
            // count from local_photo_assets. The existing gate coalesces bursts
            // and preserves pending work while hashing is active.
            startBackgroundProcessing()
        }
        .onReceive(photoLibraryManager.$libraryRevision.receive(on: RunLoop.main)) { _ in
            let positionsChanged = photoLibraryManager.assetIndexGeneration != countedIndexGeneration
            if positionsChanged { cachedNotUploadedCount = nil }
            // Coalesce PhotoKit notifications (including album membership edits).
            libraryRefreshTask?.cancel()
            libraryRefreshTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                // PhotoKit refreshes must not clear an active selection, but
                // identifiers of assets actually deleted from the library
                // should not remain selected. Only reconcile a finished
                // identifier snapshot, never the transient empty one.
                if isSelectionMode && !selectedAssets.isEmpty &&
                   (currentFilter == .all || currentFilter == .notUploaded) {
                    if photoLibraryManager.orderedIdentifiersGeneration == photoLibraryManager.assetFetchGeneration {
                        selectedAssets.formIntersection(Set(photoLibraryManager.orderedLocalIdentifiers))
                    } else {
                        // Selection identity must also survive deletions and
                        // Limited Photos access changes while using the All grid.
                        photoLibraryManager.requestIdentifierSnapshot()
                    }
                }
                if positionsChanged { recomputeCounts() }
                if currentFilter == .favorites || currentFilter == .album {
                    refreshPhotoKitFilter()
                }
            }
        }
    }

    private func scheduleCountRefresh() {
        countRefreshTask?.cancel()
        countRefreshTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            recomputeCounts()
        }
    }
    
    /// Long translations must not push the main action into the overflow menu.
    @ToolbarContentBuilder
    private var uploadToolbarItem: some ToolbarContent {
        let item = ToolbarItem(placement: .bottomBar) {
            Button(L10n.PhotoGrid.upload(selectedAssets.count)) {
                upload(selectedAssets)
            }
            .fontWeight(.semibold)
            .disabled(selectedAssets.isEmpty || isSelectingAll)
        }
        if #available(iOS 27.0, *) {
            item.visibilityPriority(.high)
        } else {
            item
        }
    }

    @ViewBuilder
    private var syncProblemView: some View {
        if let syncProblem {
            HStack(spacing: 12) {
                InlineMessage(text: syncProblem, kind: .warning)
                Button(L10n.InitialSetup.retry, action: performAutoSync)
                    .font(.subheadline.weight(.semibold))
                    .opacity(isSyncing ? 0 : 1)
                    .overlay { if isSyncing { ProgressView() } }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(.systemGray6))
        }
    }

    @ViewBuilder
    private var processingStatusView: some View {
        // Only the list of photos without a backup is incomplete without them.
        let explainsOlderChanges = isReadingOlderChanges && currentFilter == .notUploaded
        if PhotoGridProcessingStripPolicy.isVisible(
            isRevealed: hashManager.showsProcessing || explainsOlderChanges,
            baselineInProgress: photoLibraryManager.foregroundBaselineProgress != nil
        ) {
            HStack(spacing: 6) {
                ProgressView()
                    .scaleEffect(0.7)
                    .padding(.vertical, 2)

                Group {
                    if processingStage == .readingPhotoLibrary {
                        ReplayProgressText(progress: photoLibraryManager.foregroundReplayProgress)
                    } else if !hashManager.showsProcessing {
                        Text(L10n.PhotoGrid.processingReadingPhotoLibrary)
                    } else {
                        Text(getProcessingStatusText())
                    }
                }
                    .font(.footnote.monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.systemGray6))
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
        } else {
            EmptyView()
        }
    }

    private func getProcessingStatusText() -> String {
        switch processingStage {
        case let .analyzing(current, total):
            return total > 0
                ? L10n.PhotoGrid.processingAnalyzing(current, total)
                : L10n.PhotoGrid.processingPreparing
        case let .checking(current, total):
            return total > 0
                ? L10n.PhotoGrid.processingComparing(current, total)
                : L10n.PhotoGrid.processingPreparing
        default:
            return L10n.PhotoGrid.processingPreparing
        }
    }

    private func getProcessingDetailText() -> String {
        if let progress = photoLibraryManager.foregroundBaselineProgress {
            return L10n.PhotoGrid.processingBaseline(progress)
        }
        return L10n.PhotoGrid.processingReadingPhotoLibrary
    }

    private var processingStage: PhotoGridProcessingStage {
        PhotoGridProcessingStage.resolve(
            statusMessage: hashManager.statusMessage,
            processed: hashManager.processedAssetsCount,
            total: hashManager.totalAssetsToProcess,
            isSyncing: isSyncing,
            foregroundWorkPreparing: foregroundWorkPreparing && !isReadingOlderChanges
        )
    }

    @ViewBuilder
    private var processingScreen: some View {
        // Keep an existing gallery browsable during a large metadata baseline.
        // A dedicated content-row status and conservative upload/count readiness
        // gates remain active; show this placeholder only before first paint.
        if hashManager.isProcessing,
           photoLibraryManager.fetchResult == nil,
           photoLibraryManager.foregroundBaselineProgress != nil {
            VStack(spacing: 20) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)

                Text(L10n.PhotoGrid.processingTitle)
                    .font(.title3.weight(.semibold))

                Text(getProcessingDetailText())
                    .font(.headline)
                    .foregroundStyle(.secondary)

                if let progress = photoLibraryManager.foregroundBaselineProgress,
                   progress.total > 0 {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 280)
                } else {
                    ProgressView()
                        .controlSize(.large)
                }

                Text(L10n.PhotoGrid.processingWaitingDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemBackground).ignoresSafeArea())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "\(L10n.PhotoGrid.processingTitle), \(getProcessingDetailText()), \(L10n.PhotoGrid.processingWaitingDetail)"
            )
            .transition(.opacity)
            .zIndex(2)
        }
    }
    
    /// A background launch builds this view too, but the system may suspend the
    /// app as soon as its background task ends. Read live: escaping closures
    /// would capture a stale `scenePhase`.
    private var isAppInBackground: Bool {
        UIApplication.shared.applicationState == .background
    }

    private func startBackgroundProcessing() {
        // performAutoSync() runs again when the scene becomes active.
        guard !isAppInBackground else { return }
        // Asset count zero is valid (all photos could be hidden or removed).
        // Wait until PhotoLibraryManager has a real fetch result before
        // creating an authoritative foreground persistent-change checkpoint.
        guard !photoLibraryManager.isLoading,
              photoLibraryManager.fetchResult != nil else { return }
        // The server-sync path may already have set the 'Preparing...' UI
        // placeholder; only an admitted hash run should defer new work.
        guard !hashManager.hasActivePipeline, !foregroundWorkPreparing else {
            foregroundRefreshPending = true
            // A sync that ends meanwhile must not keep the grid waiting for them.
            if isReadingOlderChanges, hashManager.isProcessing, !hashManager.hasActivePipeline {
                hashManager.clearPreparingState()
            }
            return
        }

        foregroundWorkPreparing = true
        hashManager.setPreparingState()
        let manager = photoLibraryManager
        // A newer live PhotoKit event can arrive while the journal is replaying.
        // Acknowledge only the revision this pass was initiated to cover.
        let inventoryRevision = manager.inventoryChangeRevision
        logDebug("Foreground PhotoKit work preparation started", category: .hash)
        Task.detached(priority: .utility) {
            // PhotoKit hash invalidation must not race with a server checksum
            // check that is about to write its verification result.
            logDebug("Foreground PhotoKit work waiting for verification gate", category: .hash)
            await ServerAssetVerificationGate.shared.acquire()
            logDebug("Foreground PhotoKit verification gate acquired", category: .hash)
            if !manager.readPhotoJournalBriefly() {
                let identifiers = manager.photoWorkBeforeOlderChanges()
                await ServerAssetVerificationGate.shared.release()
                await MainActor.run { processBeforeOlderChanges(identifiers) }
                await manager.readOlderPhotoChanges()
                await ServerAssetVerificationGate.shared.acquire()
            }
            let work = manager.prepareForegroundPhotoWork()
            await ServerAssetVerificationGate.shared.release()
            logDebug("Foreground PhotoKit verification gate released", category: .hash)
            await MainActor.run {
                logDebug("Foreground PhotoKit preparation completed", category: .hash)
                foregroundWorkPreparing = false
                isReadingOlderChanges = false
                // Unacknowledged work is prepared again in the foreground.
                guard !isAppInBackground else { return }
                // Which photos are uploaded is known once their inventory is complete.
                manager.refreshServerAssets()
                if hashManager.hasActivePipeline {
                    // Another legitimate hash run won admission while PhotoKit
                    // was preparing; leave the new work queued for the next pass.
                    foregroundRefreshPending = true
                    return
                }
                switch work {
                case .incremental(let identifiers):
                    manager.acknowledgeInventoryReconciliation(through: inventoryRevision)
                    // A zero-length delta still starts server status checks.
                    hashManager.startBackgroundProcessing(identifiers: identifiers)
                case .fallbackSnapshot(let snapshots):
                    hashManager.startBackgroundProcessing(snapshots: snapshots)
                case .unavailable:
                    hashManager.clearPreparingState()
                }
                if foregroundRefreshPending && !hashManager.hasActivePipeline {
                    foregroundRefreshPending = false
                    startBackgroundProcessing()
                }
            }
        }
    }

    private func processBeforeOlderChanges(_ identifiers: [String]) {
        isReadingOlderChanges = true
        guard !hashManager.hasActivePipeline else { return }
        if identifiers.isEmpty || isAppInBackground {
            hashManager.clearPreparingState()
        } else {
            hashManager.startBackgroundProcessing(identifiers: identifiers, onlyThese: true)
        }
    }

    // MARK: - Photo Grid Content
    
    private var photoGridContent: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                // Keep both progress stages below the NavigationView toolbar.
                // Filter / Select controls always retain their full toolbar row.
                PhotoKitBaselineBanner()
                syncProblemView
                processingStatusView
                if currentFilter != .all {
                    filterIndicatorView
                }

                simpleGridView
                    // Scroll content under the tab bar, as SwiftUI's ScrollView did;
                    // the collection view insets its content for the safe area.
                    .ignoresSafeArea(.container, edges: .bottom)
                    .overlay { emptyStateView }
                    .overlay(alignment: .bottom) { backupPrompt }
                    .overlay {
                        if displayCount > 0 {
                            GridScrubber(
                                state: scrubberState, onScrub: { cellLocator.position = $0 }, onAdjust: scrollByMonth
                            )
                            .padding(.vertical, 8)
                            // In landscape the grid ends before the screen does.
                            .clipped()
                        }
                    }
                    .sensoryFeedback(.selection, trigger: selectedAssets.count)
                    .sensoryFeedback(.impact, trigger: isSelectionMode) { _, isSelecting in isSelecting }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .onChange(of: refreshToken) { _, _ in
                // Visible cells are rebound without onAppear after PhotoKit changes.
                refreshCurrentVisibleDate()
            }
            .onAppear { gridContainerWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { _, w in gridContainerWidth = w }
            .onChange(of: thumbnailTargetSize) { _, _ in
                stopPrefetching()
                if displayCount > 0 {
                    prefetchThumbnails(aroundDisplayIndex: cellLocator.firstVisibleItem ?? 0)
                }
            }
        }
    }
    
    // MARK: - Grid View with Dynamic Title
    
    @State private var titleState = GridTitleState()
    @State private var scrubberState = GridScrubberState()
    
    private var selectionTitle: String? {
        guard isSelectionMode else { return nil }
        return selectedAssets.isEmpty
            ? L10n.PhotoGrid.selectItems : L10n.PhotoGrid.selectedCount(selectedAssets.count)
    }
    
    private var simpleGridView: some View {
        PhotoGridCollectionView(
            timeline: timeline,
            resetToken: gridResetToken,
            locator: cellLocator,
            scrubber: scrubberState,
            isSelectionMode: isSelectionMode,
            spacing: Self.gridSpacing,
            horizontalPadding: Self.gridHorizontalPadding,
            cell: { gridCell(at: $0) },
            onCellHidden: { refreshCurrentVisibleDate() },
            onDateRead: { showDate($0) },
            onScrolledPastTopChanged: { titleState.isScrolledPastTop = $0 },
            onRefresh: { await refreshPhotosAsync() },
            onDragBegan: { handleDragBegan(at: $0) },
            onDragChanged: { handleDragChanged(at: $0) },
            onDragEnded: { handleDragEnded() }
        )
    }
    
    private func refreshCurrentVisibleDate() {
        if let datedItem { showDate(timeline.date(at: datedItem)) }
    }

    private func showDate(_ date: Date) {
        guard date > .distantPast else { return }
        let newText = DateFormatting.formatSectionDate(date)
        if newText != titleState.visibleDate {
            titleState.visibleDate = newText
        }
        let month = DateFormatting.formatMonth(date)
        if month != scrubberState.month {
            scrubberState.month = month
        }
    }

    /// The photo whose date the title and the scrubber show.
    private var datedItem: Int? {
        // The row of the month gone to can start with photos of a later month, and
        // the last months cannot be scrolled to the top.
        if let target = scrubberState.monthTarget, target.displayCount == displayCount { return target.item }
        guard let first = cellLocator.firstVisibleItem, first < displayCount else { return nil }
        return first
    }
    
    /// VoiceOver cannot drag the scrubber and steps from month to month instead.
    private func scrollByMonth(_ direction: AccessibilityAdjustmentDirection) {
        guard let displayIndex = datedItem,
              let target = LibraryTimeline.newestOfMonth(
                  older: direction == .decrement, than: displayIndex, count: displayCount, date: timeline.date(at:)
              ) else { return }
        cellLocator.scrollToTop(item: target)
        // Before the grid reports the move, which would clear the month again.
        scrubberState.position = cellLocator.position
        scrubberState.monthTarget = (target, displayCount)
        refreshCurrentVisibleDate()
    }

    /// Library position of a photo from its position among the displayed photos
    /// of this device.
    private func resolveActualIndex(_ localIndex: Int) -> Int {
        switch currentFilter {
        case .all:
            return localIndex
        case .notUploaded, .favorites, .album:
            guard localIndex < filteredIndices.count else { return localIndex }
            return filteredIndices[localIndex]
        }
    }

    /// Nil for photos that are only on the server.
    private func localAsset(at displayIndex: Int) -> PHAsset? {
        guard case .local(let localIndex) = timeline[displayIndex] else { return nil }
        return assetForDisplay(at: resolveActualIndex(localIndex))
    }
    
    /// Resolve against the fetch that created the filtered index, not the
    /// manager's potentially newer fetch during in-progress enumeration.
    private func assetForDisplay(at actualIndex: Int) -> PHAsset? {
        if currentFilter == .all {
            return photoLibraryManager.asset(at: actualIndex)
        }
        return filteredPhotos?.photo(at: actualIndex)
    }

    // MARK: - Grid Item View

    @ViewBuilder
    private func gridCell(at displayIndex: Int) -> some View {
        switch timeline[displayIndex] {
        case .local(let localIndex):
            gridItemView(assetIndex: resolveActualIndex(localIndex), displayIndex: displayIndex)
        case .server(let asset):
            ServerThumbnailView(
                asset: asset,
                isSelectionMode: isSelectionMode,
                connection: { settingsManager.remoteConnection }
            )
            // The grid reuses a display index for another photo after an insert.
            .id(asset.id)
            .onTapGesture {
                if !isSelectionMode { openPhotoDetail(at: displayIndex) }
            }
            .onAppear { onItemAppear(displayIndex: displayIndex) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityTitle(isVideo: asset.isVideo, date: asset.creationDate))
            .accessibilityValue(asset.isFavorite
                ? "\(L10n.SyncStatus.serverOnly), \(L10n.PhotoGrid.itemFavorite)" : L10n.SyncStatus.serverOnly)
            .accessibilityAddTraits(.isButton)
        }
    }
    
    @ViewBuilder
    private func gridItemView(assetIndex: Int, displayIndex: Int) -> some View {
        PhotoGridItemView(
            photoLibraryManager: photoLibraryManager,
            statusCache: hashManager.syncStatusCache,
            filteredPhotos: currentFilter == .all ? nil : fetchStorage.filteredSnapshot,
            assetIndex: assetIndex,
            isSelectionMode: isSelectionMode,
            selectedAssets: $selectedAssets,
            refreshToken: refreshToken,
            thumbnailTargetSize: thumbnailTargetSize,
            onEvent: { event in
                handleCellEvent(event, displayIndex: displayIndex, assetIndex: assetIndex)
            }
        )
        .clipped()
    }

    private func handleCellEvent(_ event: GridCellEvent, displayIndex: Int, assetIndex: Int) {
        switch event {
        case .tap:
            if isSelectionMode {
                guard canSelectDisplayedPhotos else { return }
                toggleSelection(at: assetIndex)
            } else {
                // Detail navigation still needs the current fetch generation.
                openPhotoDetail(at: displayIndex)
            }
        case .longPress:
            guard canSelectDisplayedPhotos else { return }
            if !isSelectionMode {
                isSelectionMode = true
                if let id = assetForDisplay(at: assetIndex)?.localIdentifier {
                    selectedAssets.insert(id)
                }
            }
        case .appear:
            onItemAppear(displayIndex: displayIndex)
        }
    }
    
    // MARK: - Empty States

    private var showsEmptyState: Bool {
        guard displayCount == 0, !isFilterLoading, !photoLibraryManager.isLoading,
              photoLibraryManager.fetchResult != nil else { return false }
        // Never claim everything is backed up while that is still being checked.
        guard currentFilter == .notUploaded else { return true }
        return filteredPhotos != nil && !hashManager.isProcessing && !isSyncing && !foregroundWorkPreparing
            && !uploadManager.isUploading && !waitingForPostUploadRefresh
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if showsEmptyState {
            Group {
                switch currentFilter {
                case .all:
                    ContentUnavailableView(
                        L10n.PhotoGrid.emptyLibraryTitle,
                        systemImage: "photo.on.rectangle",
                        description: Text(L10n.PhotoGrid.emptyLibraryMessage)
                    )
                case .notUploaded:
                    ContentUnavailableView(
                        L10n.PhotoGrid.emptyNotUploadedTitle,
                        systemImage: "checkmark.icloud",
                        description: Text(L10n.PhotoGrid.emptyNotUploadedMessage)
                    )
                case .favorites:
                    ContentUnavailableView(
                        L10n.PhotoGrid.emptyFavoritesTitle,
                        systemImage: "heart",
                        description: Text(L10n.PhotoGrid.emptyFavoritesMessage)
                    )
                case .album:
                    ContentUnavailableView(L10n.PhotoGrid.emptyAlbumTitle, systemImage: "rectangle.stack")
                }
            }
            // Pull-to-refresh belongs to the grid underneath.
            .allowsHitTesting(false)
        }
    }

    // MARK: - Backup Prompt

    /// Trustworthy number of items left to upload, nil while it is unknown,
    /// zero, or already being worked on.
    private var backupPromptCount: Int? {
        guard !isSelectionMode, canPresentNotUploadedCount, uploadManager.uploadQueue.isEmpty,
              let count = cachedNotUploadedCount, count > 0 else { return nil }
        return count
    }

    /// Floats over the grid so its arrival never shifts the photos.
    private var backupPrompt: some View {
        ZStack {
            if let count = backupPromptCount {
                if currentFilter == .all {
                    Button {
                        applyFilter(.notUploaded)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: PhotoSyncStatus.notUploaded.symbolName)
                                .foregroundStyle(.tint)
                            Text(L10n.PhotoGrid.notUploadedCount(count))
                                .monospacedDigit()
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .frame(minHeight: 46)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .floatingCapsule()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if currentFilter == .notUploaded, displayCount > 0 {
                    Button {
                        showingUploadConfirmation = true
                    } label: {
                        Label(L10n.PhotoGrid.uploadAll(displayCount), systemImage: "arrow.up")
                            .fontWeight(.semibold)
                            .monospacedDigit()
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .disabled(isSelectingAll)
                    .shadow(color: .black.opacity(0.2), radius: 10, y: 3)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .padding(.bottom, 12)
        .animation(.snappy, value: backupPromptCount == nil)
    }

    private var filterIndicatorView: some View {
        HStack(spacing: 8) {
            Image(systemName: currentFilter.iconName)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(currentFilter == .album ? (selectedAlbum?.title ?? L10n.PhotoGrid.filterAlbum) : currentFilter.localizedTitle)
                .font(.subheadline)
                .lineLimit(1)
            // A PhotoKit refresh can be in flight while we still display a
            // valid previous PHFetchResult. Keep its count visible instead of
            // replacing the number with an indefinite loading spinner.
            // Only show progress before the first filtered snapshot exists.
            if isFilterLoading && filteredPhotos == nil {
                ProgressView()
                    .scaleEffect(0.7)
            } else if currentFilter == .notUploaded && !canPresentNotUploadedCount {
                HStack(spacing: 4) {
                    ProgressView()
                        .scaleEffect(0.65)
                    Text(L10n.PhotoGrid.filterUpdating)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .accessibilityLabel(L10n.PhotoGrid.filterUpdating)
            } else {
                Text(L10n.PhotoGrid.filterActive(displayCount))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 4)
            Button {
                applyFilter(.all)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L10n.PhotoGrid.filterClear)
        }
        .padding(.leading, 16)
        .background(Color(.systemGray6))
    }

    @ViewBuilder
    private var filterMenuButton: some View {
        Menu {
            ForEach(PhotoFilterOption.allCases) { option in
                Button {
                    if option == .album {
                        albumSearch = ""
                        isAlbumPickerPresented = true
                    } else {
                        applyFilter(option)
                    }
                } label: {
                    Label {
                        if option == .notUploaded,
                           canPresentNotUploadedCount,
                           let count = cachedNotUploadedCount {
                            Text("\(option.localizedTitle) (\(count))")
                        } else {
                            Text(option.localizedTitle)
                        }
                    } icon: {
                        if currentFilter == option {
                            Image(systemName: "checkmark")
                        } else {
                            Image(systemName: option.iconName)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: currentFilter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                .foregroundStyle(currentFilter == .all ? Color.primary : Color.accentColor)
        }
        .accessibilityLabel(L10n.PhotoGrid.filterButton)
        .accessibilityValue(currentFilter.localizedTitle)
    }

    private var albumPickerSheet: some View {
        NavigationStack {
            List {
                if isLoadingAlbums {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                } else if visibleAlbumChoices.isEmpty {
                    Text(L10n.PhotoGrid.filterNoAlbums)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(visibleAlbumChoices) { album in
                        Button {
                            selectedAlbum = album
                            isAlbumPickerPresented = false
                            applyFilter(.album)
                        } label: {
                            HStack {
                                Text(album.title)
                                    .foregroundColor(.primary)
                                Spacer()
                                if currentFilter == .album && selectedAlbum?.id == album.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(L10n.PhotoGrid.filterChooseAlbum)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $albumSearch)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.PhotoGrid.cancel) {
                        isAlbumPickerPresented = false
                    }
                }
            }
            .task {
                loadAlbumChoices()
            }
        }
    }

    private func loadAlbumChoices() {
        albumLoadTask?.cancel()
        isLoadingAlbums = true
        albumLoadTask = Task {
            let albums = await Task.detached(priority: .utility) {
                PhotoLibraryManager.availableAlbums()
            }.value
            guard !Task.isCancelled else { return }
            albumChoices = albums
            isLoadingAlbums = false
        }
    }

    // MARK: - Filter Cache Management

    private func applyFilter(_ filter: PhotoFilterOption) {
        stopPrefetching()
        gridResetToken = UUID()
        selectionTask?.cancel()
        isSelectingAll = false
        selectedAssets.removeAll()
        dragState.reset()
        scrubberState.monthTarget = nil
        photoFilterTask?.cancel()
        photoFilterVersion += 1
        isFilterLoading = false
        currentFilter = filter
        filteredIndices = []
        filteredTimeline = LibraryTimeline()
        filteredPhotos = nil
        fetchStorage.filteredIndexGeneration = nil
        filteredIndicesGeneration = nil
        if showingPhotoDetail { showingPhotoDetail = false }
        if filter != .album {
            selectedAlbum = nil
        }

        switch filter {
        case .notUploaded:
            if let previousPhotos = cachedNotUploadedPhotos {
                filteredIndices = cachedNotUploadedIndices
                filteredPhotos = previousPhotos
                fetchStorage.filteredIndexGeneration = fetchStorage.cachedNotUploadedIndexGeneration
                filteredIndicesGeneration = cachedNotUploadedGeneration
            }
            let isCurrent = filteredIndicesGeneration == photoLibraryManager.assetFetchGeneration
            isFilterLoading = !isCurrent && photoLibraryManager.assetCount > 0
            logDebug(
                "Not-uploaded filter opened: visible=\(displayCount), current=\(isCurrent), " +
                "assets=\(photoLibraryManager.assetCount), generation=\(photoLibraryManager.assetFetchGeneration)",
                category: .app
            )
            recomputeCounts()
        case .favorites, .album:
            refreshPhotoKitFilter()
        case .all:
            refreshToken = UUID()
        }
    }

    /// Only enumerate the selected PhotoKit collection off the main actor. The
    /// resulting indices refer to the main gallery's original fetch order.
    private func refreshPhotoKitFilter() {
        guard currentFilter == .favorites || currentFilter == .album else { return }
        photoFilterTask?.cancel()
        photoFilterVersion += 1
        let version = photoFilterVersion
        let filter = currentFilter
        let generation = photoLibraryManager.assetFetchGeneration
        let identifiers = photoLibraryManager.orderedLocalIdentifiers
        let albumID = selectedAlbum?.id
        let shouldReconcileSelection = isSelectionMode && !selectedAssets.isEmpty

        // An all-assets fetch is published before its corresponding identifier
        // snapshot is built. Do not interpret index-based filters in that gap.
        guard photoLibraryManager.orderedIdentifiersGeneration == generation else {
            filteredIndicesGeneration = nil
            isFilterLoading = photoLibraryManager.assetCount > 0
            photoLibraryManager.requestIdentifierSnapshot()
            return
        }

        selectionTask?.cancel()
        isSelectingAll = false
        isFilterLoading = true

        photoFilterTask = Task.detached(priority: .utility) {
            let indices: [Int]
            switch filter {
            case .favorites:
                indices = PhotoLibraryManager.favoriteIndices(in: identifiers)
            case .album:
                if let albumID {
                    indices = PhotoLibraryManager.albumIndices(in: identifiers, albumID: albumID)
                } else {
                    indices = []
                }
            default:
                indices = []
            }

            guard !Task.isCancelled else { return }

            // Build membership off-main only if a selection existed at task
            // start; most filter refreshes need no extra set of identifiers.
            // Later selection edits are reconciled against the CURRENT set
            // when publishing, not against an obsolete selection snapshot.
            let visibleIdentifiers: Set<String>? = shouldReconcileSelection
                ? Set(indices.map { identifiers[$0] }) : nil
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard !Task.isCancelled, version == self.photoFilterVersion,
                      self.currentFilter == filter,
                      self.photoLibraryManager.assetFetchGeneration == generation,
                      self.photoLibraryManager.orderedIdentifiersGeneration == generation,
                      let photos = self.photos(at: indices) else { return }

                let timeline = LibraryTimeline(
                    photos: photos,
                    serverAssets: filter == .favorites ? self.photoLibraryManager.serverAssets.filter(\.isFavorite) : []
                )
                if self.showingPhotoDetail, self.filteredIndices != indices ||
                    self.filteredTimeline.serverAssets != timeline.serverAssets {
                    // PhotoDetailView stores its PHAsset in @State; dismiss rather
                    // than leave it showing a removed/incorrect album item.
                    self.showingPhotoDetail = false
                }
                if self.isSelectionMode, let visibleIdentifiers {
                    self.selectedAssets.formIntersection(visibleIdentifiers)
                }
                self.filteredIndices = indices
                self.filteredTimeline = timeline
                self.filteredPhotos = photos
                self.fetchStorage.filteredIndexGeneration = self.photoLibraryManager.assetIndexGeneration
                self.filteredIndicesGeneration = generation
                self.isFilterLoading = false
                self.refreshToken = UUID()
            }
        }
    }

    private func syncPendingICloudIds() {
        let serverURL = settingsManager.activeServerURL
        let apiKey = settingsManager.apiKey
        guard !serverURL.isEmpty && !apiKey.isEmpty else { return }
        // Drain once: repeated view refreshes must not submit the same
        // metadata updates while an earlier request is still in flight.
        let updates = hashManager.pendingICloudIdUpdates
        guard !updates.isEmpty else { return }
        hashManager.pendingICloudIdUpdates = []

        logDebug("Syncing \(updates.count) pending iCloud ID updates to server", category: .api)

        Task {
            let batchSize = 500
            var successCount = 0
            var skipCount = 0

            // Immich rejects a whole request when any one asset is not
            // writable (partner or locked assets), so split until only the
            // rejected assets are skipped.
            func send(_ batch: ArraySlice<HashManager.PendingMetadataUpdate>) async throws {
                let items = batch.map { update in
                    MetadataUpdateItem(
                        assetId: update.immichId,
                        key: RemoteAssetMetadataItem.mobileAppKey,
                        value: update.value
                    )
                }
                do {
                    try await ImmichAPIService.shared.updateBulkAssetMetadata(
                        items: items,
                        serverURL: serverURL,
                        apiKey: apiKey
                    )
                    successCount += batch.count
                } catch ImmichAPIError.serverError(let statusCode, _) where statusCode == 400 || statusCode == 403 {
                    guard batch.count > 1 else {
                        skipCount += 1
                        return
                    }
                    let middle = batch.startIndex + batch.count / 2
                    try await send(batch[batch.startIndex..<middle])
                    try await send(batch[middle..<batch.endIndex])
                }
            }

            for batchStart in stride(from: 0, to: updates.count, by: batchSize) {
                let batch = updates[batchStart..<min(batchStart + batchSize, updates.count)]

                do {
                    try await send(batch)
                } catch {
                    logWarning("Failed to update iCloud ID batch: \(error.localizedDescription)", category: .api)
                    // The hash check was committed before metadata upload.
                    // A transient failure must persistently make these assets
                    // discoverable by the next run, not just requeue in memory
                    // (which the next processing start can otherwise clear).
                    let identifiers = batch.map(\.localIdentifier)
                    let restored = await Task.detached(priority: .utility) {
                        DatabaseManager.shared.invalidateHashChecksForLocalIdentifiers(identifiers)
                    }.value
                    if !restored {
                        logError("Could not persist metadata retry for \(batch.count) assets", category: .database)
                    }
                }
            }

            logInfo("iCloud ID sync done: \(successCount) updated, \(skipCount) skipped (no access)", category: .api)
        }
    }

    /// The badge comes from the durable PhotoKit-ID inventory joined to SQLite
    /// upload state. Only the actual Not Uploaded gallery needs an ordered
    /// identifier scan to build its display positions; never enumerate Photos
    /// merely to display a menu badge.
    @MainActor
    private func recomputeCounts() {
        let manager = photoLibraryManager
        let hash = hashManager

        recomputeTask?.cancel()

        countComputeVersion += 1
        let version = countComputeVersion

        // Never treat an empty/not-yet-loaded status map as evidence that all
        // photos still need uploading. A provisional status snapshot may still
        // build the user's Not Uploaded index while its count remains hidden.
        if !canPresentNotUploadedCount { cachedNotUploadedCount = nil }
        guard canBuildNotUploadedFilter else { return }
        guard canPresentNotUploadedCount || currentFilter == .notUploaded else { return }

        if currentFilter == .notUploaded,
           manager.orderedIdentifiersGeneration != manager.assetFetchGeneration {
            manager.requestIdentifierSnapshot()
            return
        }
        countedIndexGeneration = manager.assetIndexGeneration

        // An indexed gallery is a presentation cache, never an authoritative
        // badge count. Rebind reusable positions, but always refresh the badge
        // independently using SQLite (even when the gallery is already cached).
        let shouldQueryAuthoritativeCount = canPresentNotUploadedCount
        let canReuseIndices =
            manager.orderedIdentifiersGeneration == manager.assetFetchGeneration &&
            fetchStorage.canReuseNotUploadedIndices(
                indexGeneration: manager.assetIndexGeneration,
                statusGeneration: syncStatusGeneration
            ) && manager.fetchResult != nil
        if canReuseIndices, let photos = photos(at: cachedNotUploadedIndices) {
            cachedNotUploadedPhotos = photos
            cachedNotUploadedGeneration = manager.assetFetchGeneration
            if currentFilter == .notUploaded, !showingPhotoDetail || filteredIndices == cachedNotUploadedIndices {
                filteredIndices = cachedNotUploadedIndices
                filteredPhotos = photos
                fetchStorage.filteredIndexGeneration = manager.assetIndexGeneration
                filteredIndicesGeneration = manager.assetFetchGeneration
                isFilterLoading = false
            }
        }

        // Task { } inherits the caller's @MainActor isolation, regardless
        // of priority. Keep the full-library status scan off the UI thread.
        recomputeTask = Task.detached(priority: .utility) { [self] in
            let (statusCache, identifiers, generation, snapshotGeneration, indexGeneration, statusGeneration, requiresIndices) = await MainActor.run {
                (hash.syncStatusCache, manager.orderedLocalIdentifiers,
                 manager.assetFetchGeneration, manager.orderedIdentifiersGeneration,
                 manager.assetIndexGeneration, self.syncStatusGeneration,
                 self.currentFilter == .notUploaded && !canReuseIndices)
            }
            guard !Task.isCancelled else { return }

            // The sole source of truth for the menu badge. Building filtered
            // indices never substitutes an in-memory count for this SQL result.
            let sqlCount = shouldQueryAuthoritativeCount
                ? DatabaseManager.shared.countNotUploadedVisibleAssets() : nil
            guard !Task.isCancelled else { return }
            if !requiresIndices || snapshotGeneration != generation {
                guard let count = sqlCount else { return }
                await MainActor.run {
                    // The badge counts library-wide rows, so a content-only fetch
                    // replacement (same positions) must not discard it.
                    guard !Task.isCancelled, version == self.countComputeVersion,
                          manager.assetIndexGeneration == indexGeneration,
                          self.syncStatusGeneration == statusGeneration,
                          self.canPresentNotUploadedCount else { return }
                    // This count cannot be used as a PhotoKit display index.
                    self.cachedNotUploadedCount = count
                }
                return
            }

            var notUploadedIndices: [Int] = []
            notUploadedIndices.reserveCapacity(identifiers.count / 4)
            var uploadedCount = 0
            for index in identifiers.indices {
                if Task.isCancelled { return }
                if statusCache[identifiers.key(at: index)] == .uploaded {
                    uploadedCount += 1
                } else {
                    notUploadedIndices.append(index)
                }
            }

            var statusEntryCount = statusCache.count
            var appliedStatusGeneration = statusGeneration
            // A transient status-cache replacement must not turn a populated
            // gallery into a false empty result. When a previously populated
            // list first reaches zero, confirm against the latest status map
            // after a short quiet interval before publishing it.
            let hadItems = await MainActor.run { (self.cachedNotUploadedCount ?? 0) > 0 }
            if notUploadedIndices.isEmpty && hadItems {
                do {
                    try await Task.sleep(nanoseconds: 400_000_000)
                } catch { return }
                guard !Task.isCancelled else { return }
                let (latestStatuses, latestGeneration, latestSnapshot, latestIndexGeneration, latestStatusGeneration) = await MainActor.run {
                    (hash.syncStatusCache, manager.assetFetchGeneration, manager.orderedIdentifiersGeneration,
                     manager.assetIndexGeneration, self.syncStatusGeneration)
                }
                guard latestIndexGeneration == indexGeneration, latestSnapshot == latestGeneration else { return }
                appliedStatusGeneration = latestStatusGeneration
                notUploadedIndices.removeAll(keepingCapacity: true)
                uploadedCount = 0
                statusEntryCount = latestStatuses.count
                for index in identifiers.indices {
                    if Task.isCancelled { return }
                    if latestStatuses[identifiers.key(at: index)] == .uploaded {
                        uploadedCount += 1
                    } else {
                        notUploadedIndices.append(index)
                    }
                }
            }

            await MainActor.run {
                // A later change may supersede either the PhotoKit generation
                // or this particular status-cache scan.
                guard !Task.isCancelled,
                      version == self.countComputeVersion,
                      manager.assetIndexGeneration == indexGeneration,
                      manager.orderedIdentifiersGeneration == manager.assetFetchGeneration,
                      self.syncStatusGeneration == appliedStatusGeneration,
                      self.canBuildNotUploadedFilter,
                      let photos = self.photos(at: notUploadedIndices) else { return }

                let previousCount = self.cachedNotUploadedCount ?? 0
                let newCount = notUploadedIndices.count
                if newCount == 0 && previousCount > 0 {
                    logWarning(
                        "Not-uploaded count dropped to zero: previous=\(previousCount), " +
                        "assets=\(identifiers.count), uploaded=\(uploadedCount), " +
                        "statusEntries=\(statusEntryCount), generation=\(generation), " +
                        "filter=\(self.currentFilter), activeHash=\(hash.isProcessing)",
                        category: .app
                    )
                } else if previousCount == 0 && newCount > 0 && self.currentFilter == .notUploaded {
                    logInfo(
                        "Not-uploaded count restored: count=\(newCount), " +
                        "assets=\(identifiers.count), statusEntries=\(statusEntryCount), " +
                        "generation=\(generation)",
                        category: .app
                    )
                }
                self.cachedNotUploadedCount = self.canPresentNotUploadedCount ? sqlCount : nil
                // Retain a valid indexed result even when another filter is
                // active; returning to Not Uploaded should be instantaneous.
                self.cachedNotUploadedIndices = notUploadedIndices
                self.cachedNotUploadedPhotos = photos
                self.fetchStorage.cachedNotUploadedIndexGeneration = manager.assetIndexGeneration
                self.fetchStorage.cachedNotUploadedStatusGeneration = appliedStatusGeneration
                self.cachedNotUploadedGeneration = manager.assetFetchGeneration

                if self.currentFilter == .notUploaded {
                    let indicesChanged = self.filteredIndices != notUploadedIndices
                    // An upload must not close the viewer it was started from.
                    if self.showingPhotoDetail && indicesChanged { return }
                    // Reloading every visible cell is only needed when positions
                    // or the fetch they index into actually changed.
                    let needsRebind = indicesChanged || self.filteredPhotos !== photos
                    if indicesChanged {
                        self.filteredIndices = notUploadedIndices
                    }
                    self.filteredPhotos = photos
                    self.fetchStorage.filteredIndexGeneration = manager.assetIndexGeneration
                    self.filteredIndicesGeneration = manager.assetFetchGeneration
                    self.isFilterLoading = false
                    if needsRebind {
                        self.refreshToken = UUID()
                    }
                }
            }
        }
    }
    
    private func openPhotoDetail(at index: Int) {
        // Keep the visible snapshot interactive while content-only updates
        // rebuild filters. Structural changes still reject stale positions.
        let canOpen = currentFilter == .all
            ? (!isFilterLoading && index >= 0 && index < displayCount)
            : fetchStorage.canOpenFilteredDetail(
                at: index, displayCount: displayCount,
                indexGeneration: photoLibraryManager.assetIndexGeneration
            )
        guard canOpen else { return }
        selectedPhotoIndex = index
        photoDetailIndexGeneration = photoLibraryManager.assetIndexGeneration
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
            showingPhotoDetail = true
        }
    }
    
    private func onItemAppear(displayIndex: Int) {
        readPhotos(around: displayIndex)
        prefetchThumbnails(aroundDisplayIndex: displayIndex)
        refreshCurrentVisibleDate()
    }

    /// PhotoKit loads 200 photos when the first of them is read, which drops frames
    /// on the main thread.
    private func readPhotos(around displayIndex: Int) {
        let timeline = timeline
        guard displayIndex < timeline.count, displayIndex / 50 != lastReadGroup else { return }
        lastReadGroup = displayIndex / 50
        let positions = max(0, displayIndex - 150)..<min(timeline.count, displayIndex + 150)
        Task.detached(priority: .userInitiated) { positions.forEach { _ = timeline.date(at: $0) } }
    }
    
    private func stopPrefetching() {
        let targetSize = lastPrefetchedTargetSize ?? thumbnailTargetSize
        if let range = lastPrefetchedRange {
            ThumbnailCache.shared.stopPrefetching(
                for: photoLibraryManager.assets(in: range), targetSize: targetSize
            )
            lastPrefetchedRange = nil
        }
        if !lastPrefetchedFilteredAssets.isEmpty {
            ThumbnailCache.shared.stopPrefetching(
                for: lastPrefetchedFilteredAssets, targetSize: targetSize
            )
            lastPrefetchedFilteredAssets = []
        }
        lastPrefetchedTargetSize = nil
    }

    private func prefetchThumbnails(aroundDisplayIndex displayIndex: Int) {
        // Avoid competing PhotoKit native allocations during resource hashing.
        guard !hashManager.isProcessing, !isFilterLoading,
              displayIndex < displayCount else { return }

        let start = max(0, displayIndex - prefetchBuffer)
        let end = min(displayCount, displayIndex + prefetchBuffer + 1)
        guard start < end else { return }
        // PhotoKit only knows the photos of this device.
        let localRange = timeline.localRange(in: start..<end)
        guard !localRange.isEmpty else { return }

        let targetSize = thumbnailTargetSize
        if let previousSize = lastPrefetchedTargetSize, previousSize != targetSize {
            stopPrefetching()
        }
        lastPrefetchedTargetSize = targetSize

        if currentFilter == .all {
            let newRange = localRange
            let previousRange = lastPrefetchedRange
            guard previousRange != newRange else { return }

            // Visible rows shift the preheat window by only one or two assets.
            // Do not repeatedly submit the entire 25-asset window to PhotoKit.
            if let previousRange {
                let stale = previousRange.filter { !newRange.contains($0) }
                if !stale.isEmpty {
                    ThumbnailCache.shared.stopPrefetching(
                        for: stale.compactMap { photoLibraryManager.asset(at: $0) },
                        targetSize: targetSize
                    )
                }
            }

            let fresh = newRange.filter { previousRange?.contains($0) != true }
            lastPrefetchedRange = newRange
            if !fresh.isEmpty {
                ThumbnailCache.shared.prefetchThumbnails(
                    for: fresh.compactMap { photoLibraryManager.asset(at: $0) },
                    targetSize: targetSize
                )
            }
            return
        }

        // For Favorites/album/not-uploaded views, neighboring display items can
        // be far apart in the full library. Preheat only those visible neighbors.
        guard filteredIndicesGeneration == photoLibraryManager.assetFetchGeneration,
              let filteredPhotos else { return }
        let assets = localRange.map { filteredPhotos[$0] }
        let currentIDs = Set(assets.map(\.localIdentifier))
        let oldIDs = Set(lastPrefetchedFilteredAssets.map(\.localIdentifier))
        let stale = lastPrefetchedFilteredAssets.filter { !currentIDs.contains($0.localIdentifier) }
        let fresh = assets.filter { !oldIDs.contains($0.localIdentifier) }
        if !stale.isEmpty { ThumbnailCache.shared.stopPrefetching(for: stale, targetSize: targetSize) }
        if !fresh.isEmpty { ThumbnailCache.shared.prefetchThumbnails(for: fresh, targetSize: targetSize) }
        lastPrefetchedFilteredAssets = assets
    }

    private func refreshPhotosAsync() async {
        performAutoSync()
        
        await photoLibraryManager.fetchAssetsAsync()
        await hashManager.refreshStatusCacheAsync()
        
        // Reset scroll tracking state
        titleState.visibleDate = ""
        titleState.isScrolledPastTop = false
        
        refreshToken = UUID()
        recomputeCounts()
    }
    
    
    private var requestPermissionView: some View {
        ContentUnavailableView {
            Label(L10n.PhotoGrid.permissionTitle, systemImage: "photo.on.rectangle")
        } description: {
            Text(L10n.PhotoGrid.permissionMessage)
        } actions: {
            Button(L10n.PhotoGrid.permissionGrant) {
                photoLibraryManager.requestAuthorization()
            }
            .buttonStyle(.borderedProminent)
        }
    }
    
    private var deniedPermissionView: some View {
        ContentUnavailableView {
            Label(L10n.PhotoGrid.permissionDeniedTitle, systemImage: "lock")
        } description: {
            Text(L10n.PhotoGrid.permissionDeniedMessage)
        } actions: {
            Button(L10n.PhotoGrid.permissionOpenSettings) {
                if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(settingsURL)
                }
            }
            .buttonStyle(.borderedProminent)
        }
    }
    
    // MARK: - Drag-to-Select
    
    /// Display indices come from the collection view's own hit testing.
    private func handleDragBegan(at idx: Int) {
        guard canSelectDisplayedPhotos, idx < displayCount else { return }
        
        dragState.baseSelection = selectedAssets
        dragState.anchorIndex = idx
        dragState.currentIndex = idx
        
        if let id = localAsset(at: idx)?.localIdentifier {
            dragState.isDeselecting = selectedAssets.contains(id)
        }
        
        applyDragRange(from: idx, to: idx)
    }
    
    private func handleDragChanged(at idx: Int) {
        guard canSelectDisplayedPhotos, let anchor = dragState.anchorIndex, idx < displayCount else { return }
        guard idx != dragState.currentIndex else { return }
        
        dragState.currentIndex = idx
        applyDragRange(from: anchor, to: idx)
    }
    
    private func handleDragEnded() {
        dragState.reset()
    }
    
    private func applyDragRange(from: Int, to: Int) {
        let lo = min(from, to)
        let hi = max(from, to)
        
        var next = dragState.baseSelection
        for i in lo...hi {
            guard let id = localAsset(at: i)?.localIdentifier else { continue }
            if dragState.isDeselecting {
                next.remove(id)
            } else {
                next.insert(id)
            }
        }
        selectedAssets = next
    }
    
    /// Collects every displayed item that is not on the server, then either
    /// selects or uploads the result.
    private func collectNotUploaded(thenUpload: Bool) {
        let statusCache = hashManager.syncStatusCache
        let filteredPhotos = currentFilter == .all ? nil : filteredPhotos
        guard canSelectDisplayedPhotos, !isSelectingAll,
              let fetchResult = filteredPhotos?.library ?? photoLibraryManager.fetchResult else { return }
        let selectedFilter = currentFilter
        // The in-memory identifier snapshot avoids PhotoKit object faulting,
        // but is only position-compatible with the fetch it was built from.
        let manager = photoLibraryManager
        let identifiers: PhotoIdentifierList? =
            fetchResult === manager.fetchResult &&
            manager.orderedIdentifiersGeneration == manager.assetFetchGeneration &&
            manager.orderedLocalIdentifiers.count == fetchResult.count
            ? manager.orderedLocalIdentifiers : nil

        isSelectingAll = true
        selectionTask?.cancel()
        // Task { } would inherit MainActor; enumerating a large library blocks the UI.
        selectionTask = Task.detached(priority: .userInitiated) { [self] in
            var ids = Set<String>()
            func include(_ id: String) {
                if (statusCache[id] ?? .pending) != .uploaded {
                    ids.insert(id)
                }
            }
            if let filteredPhotos {
                ids.reserveCapacity(filteredPhotos.indices.count)
                for index in filteredPhotos.indices {
                    if Task.isCancelled { return }
                    include(filteredPhotos.identifiers[index])
                }
            } else if let identifiers {
                ids.reserveCapacity(identifiers.count / 4)
                for id in identifiers {
                    if Task.isCancelled { return }
                    include(id)
                }
            } else {
                ids.reserveCapacity(fetchResult.count / 4)
                PhotoLibraryManager.temporaryLibraryFetch().enumerateObjects { asset, _, stop in
                    if Task.isCancelled {
                        stop.pointee = true
                        return
                    }
                    include(asset.localIdentifier)
                }
            }

            await MainActor.run {
                guard !Task.isCancelled else { return }
                let displayedFetch = self.currentFilter == .all
                    ? self.photoLibraryManager.fetchResult : self.filteredPhotos?.library
                self.isSelectingAll = false
                guard self.currentFilter == selectedFilter, displayedFetch === fetchResult else { return }
                if thenUpload {
                    self.upload(ids)
                } else if self.isSelectionMode {
                    self.selectedAssets = ids
                }
            }
        }
    }

    private func toggleSelection(at index: Int) {
        guard let identifier = assetForDisplay(at: index)?.localIdentifier else { return }
        if selectedAssets.contains(identifier) {
            selectedAssets.remove(identifier)
        } else {
            selectedAssets.insert(identifier)
        }
    }
    
    private func upload(_ identifiers: Set<String>) {
        // Identifiers are stable across PhotoKit generations; resolve
        // them against the CURRENT library when the upload actually begins.
        guard !identifiers.isEmpty else { return }
        let identifiersToUpload = Array(identifiers)
        let manager = uploadManager

        // End this selection session immediately. The PhotoKit fetch below may
        // take time; its eventual completion must not cancel a NEW selection
        // session the user has started in the meantime.
        selectionTask?.cancel()
        selectionTask = nil
        isSelectingAll = false
        isSelectionMode = false
        selectedAssets.removeAll()
        dragState.reset()

        Task.detached(priority: .userInitiated) {
            // Uploads in the order of the grid.
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiersToUpload, options: options)
            var assetsToUpload: [PHAsset] = []
            assetsToUpload.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in
                assetsToUpload.append(asset)
            }
            
            await MainActor.run {
                manager.uploadAssets(assetsToUpload)
            }
        }
    }
    
    // MARK: - Auto Sync
    
    private func performAutoSync() {
        guard !isAppInBackground else { return }
        let serverURL = settingsManager.activeServerURL
        let apiKey = settingsManager.apiKey

        if !hashManager.isProcessing {
            hashManager.setPreparingState()
        }
        
        guard !serverURL.isEmpty && !apiKey.isEmpty else {
            logDebug("Server sync skipped: server not configured", category: .sync)
            startBackgroundProcessing()
            return
        }
        
        guard !isSyncing else {
            logDebug("Server sync skipped: sync already in progress", category: .sync)
            return
        }
        
        isSyncing = true
        wasSuspendedWhileSyncing = false
        
        ServerAssetSyncService.shared.syncServerAssets(
            serverURL: serverURL,
            apiKey: apiKey
        ) { [self] result in
            DispatchQueue.main.async {
                self.isSyncing = false
                self.handleSyncResult(result)
            }
        }
    }
    
    private func handleSyncResult(_ result: Result<SyncResult, Error>) {
        switch result {
        case .success(let syncResult):
            logInfo("Auto sync completed: \(syncResult.syncType), total: \(syncResult.totalAssets), upserted: \(syncResult.upsertedCount), deleted: \(syncResult.deletedCount)", category: .sync)
            
            syncProblem = nil
            hashManager.refreshStatusCache()
            photoLibraryManager.refreshServerAssets(serverChanged: syncResult.hasChanges)
            
        case .failure(let error):
            logError("Auto sync failed: \(error.localizedDescription)", category: .sync)
            if wasSuspendedWhileSyncing {
                performAutoSync()
                return
            }
            // A SyncError concerns this device, not the server.
            if !(error is SyncError) {
                syncProblem = UserFacingError.message(for: error, context: .upload)
            }
        }
        startBackgroundProcessing()
    }
}

// MARK: - PhotoGridItemView

/// `Text` defers date formatting until assistive technology asks for it.
@MainActor
private func accessibilityTitle(isVideo: Bool, date: Date?) -> Text {
    let kind = Text(verbatim: isVideo ? L10n.PhotoGrid.itemVideo : L10n.PhotoGrid.itemPhoto)
    guard let date else { return kind }
    let style = Date.FormatStyle(date: .long, time: .shortened).locale(LanguageManager.shared.locale)
    return kind + Text(verbatim: ", ") + Text(date, format: style)
}

private enum GridCellEvent {
    case tap, longPress, appear
}

private struct PhotoGridItemView: View {
    let photoLibraryManager: PhotoLibraryManager
    /// Read in body rather than subscribed per cell, so a status flush costs
    /// no Combine delivery per cell.
    let statusCache: PhotoStatusTable
    let filteredPhotos: PhotoGridFetchStorage<FilteredPhotos>.Snapshot?
    let assetIndex: Int
    let isSelectionMode: Bool
    @Binding var selectedAssets: Set<String>
    let refreshToken: UUID
    let thumbnailTargetSize: CGSize
    let onEvent: (GridCellEvent) -> Void
    
    @State private var asset: PHAsset?
    @State private var isCellActive = false
    @State private var appliedEditGeneration: Int?
    @State private var observedAssetIdentifier: String?
    @State private var observedContentRevision: PhotoAssetContentRevision?
    
    private var isSelected: Bool {
        asset.map { selectedAssets.contains($0.localIdentifier) } ?? false
    }

    private var title: Text {
        guard let asset else { return Text(verbatim: "") }
        return accessibilityTitle(isVideo: asset.mediaType == .video, date: asset.creationDate)
    }

    private var accessibilityStatus: Text {
        guard let asset else { return Text(verbatim: "") }
        let status = (statusCache[asset.localIdentifier] ?? .pending).localizedTitle
        return Text(verbatim: asset.isFavorite ? "\(status), \(L10n.PhotoGrid.itemFavorite)" : status)
    }

    var body: some View {
        Group {
            if let asset = asset {
                PhotoThumbnailView(
                    asset: asset,
                    isSelected: isSelected,
                    isSelectionMode: isSelectionMode,
                    syncStatus: statusCache[asset.localIdentifier] ?? .pending,
                    targetSize: thumbnailTargetSize,
                    editGeneration: appliedEditGeneration
                )
                // The grid can reuse the same display index after an insert or
                // filter change. Never reuse the previous photo's @State image.
                .id(asset.localIdentifier)
            } else {
                Color(.secondarySystemFill)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(accessibilityStatus)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { onEvent(.tap) }
        .onTapGesture {
            onEvent(.tap)
        }
        .onLongPressGesture {
            onEvent(.longPress)
        }
        .onAppear {
            isCellActive = true
            loadAsset()
            onEvent(.appear)
        }
        .onDisappear {
            isCellActive = false
            // Prefetched or recycled cells must not keep PhotoKit objects.
            asset = nil
            appliedEditGeneration = nil
            observedAssetIdentifier = nil
            observedContentRevision = nil
        }
        .onChange(of: assetIndex) { _, _ in
            // Rebind only visible rows. Offscreen rows have released their assets.
            if isCellActive { loadAsset() }
        }
        .onChange(of: refreshToken) { _, _ in
            // Update visible cells after a PhotoKit fetch replacement without
            // rematerializing assets for cells that are not on screen.
            if isCellActive { loadAsset() }
        }
    }
    
    private func loadAsset() {
        let newAsset: PHAsset?
        if let filteredPhotos {
            // An expired filtered binding stays empty. Falling back to the
            // manager would resolve this old index against a different fetch.
            newAsset = filteredPhotos.value?.photo(at: assetIndex)
        } else {
            newAsset = photoLibraryManager.asset(at: assetIndex)
        }
        asset = newAsset
        if let id = newAsset?.localIdentifier {
            let isCurrentFetch = filteredPhotos == nil ||
                filteredPhotos?.value?.library === photoLibraryManager.fetchResult
            if isCurrentFetch {
                // Compare PhotoKit's actual cache invalidation revision, rather
                // than a mutable changed-ID set from the latest notification.
                let revision = ThumbnailCache.shared.contentRevision(for: id)
                let needsContentRefresh = PhotoAssetContentRevision.needsReload(
                    previousIdentifier: observedAssetIdentifier,
                    previousRevision: observedContentRevision,
                    currentIdentifier: id,
                    currentRevision: revision
                )
                if observedAssetIdentifier != id {
                    // .id(asset.localIdentifier) replaces the thumbnail on reuse.
                    appliedEditGeneration = nil
                } else if needsContentRefresh {
                    // Retain this token across unrelated updates until the next
                    // real edit, rather than hiding a not-yet-rendered change.
                    appliedEditGeneration = photoLibraryManager.assetFetchGeneration
                }
                observedAssetIdentifier = id
                observedContentRevision = revision
            }
        } else {
            appliedEditGeneration = nil
            observedAssetIdentifier = nil
            observedContentRevision = nil
        }
    }
}

#Preview {
    PhotoGridView()
        .environmentObject(SettingsManager())
        .environmentObject(UploadManager())
}
