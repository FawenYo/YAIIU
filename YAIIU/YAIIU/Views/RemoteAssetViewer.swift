import AVFoundation
import Combine
import SwiftUI
import UIKit

/// Full-screen pages of the server library. Swipe sideways to browse, down to close.
struct RemoteAssetViewer: View {
    let timeline: RemoteTimeline
    /// Receives the page that was open last, so the grid can scroll to it.
    let onClose: (IndexPath) -> Void
    @StateObject private var viewer: RemoteViewerState

    init(timeline: RemoteTimeline, position: IndexPath, onClose: @escaping (IndexPath) -> Void) {
        self.timeline = timeline
        self.onClose = onClose
        _viewer = StateObject(wrappedValue: RemoteViewerState(timeline: timeline, position: position))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RemotePager(timeline: timeline, viewer: viewer, onClose: close)
                .ignoresSafeArea()
            // Above the pager, so moving the playback position never turns the page.
            if let player = viewer.player, let duration = viewer.asset?.durationMilliseconds {
                VideoControlsOverlay(
                    player: player,
                    duration: Double(duration) / 1000,
                    isPlaying: $viewer.isPlaying,
                    isVisible: $viewer.isChromeVisible
                )
                .id(ObjectIdentifier(player))
            }
            topBar
        }
        .statusBarHidden(!viewer.isChromeVisible)
        .accessibilityAction(.escape, close)
        .onDisappear { viewer.stopVideo() }
    }

    private var topBar: some View {
        VStack {
            HStack(spacing: 10) {
                ViewerBarButton(title: L10n.PhotoDetail.close, symbol: "xmark", action: close)
                // Playback controls use the trailing edge of a video.
                if viewer.asset?.isImage == true, let date = viewer.asset?.localizedCaptureDate {
                    Text(date)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .floatingCapsule()
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            Spacer()
        }
        .environment(\.colorScheme, .dark)
        .opacity(viewer.isChromeVisible ? 1 : 0)
        .allowsHitTesting(viewer.isChromeVisible)
    }

    private func close() {
        onClose(viewer.position)
    }
}

// MARK: - State

/// What the open page shows. One player exists at a time, for the open video.
@MainActor
final class RemoteViewerState: ObservableObject {
    @Published private(set) var position: IndexPath
    @Published private(set) var asset: RemoteAsset?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var videoPhase = MediaLoadPhase.loaded
    @Published var isPlaying = false
    @Published var isChromeVisible = true
    /// Dragging moves a zoomed photo instead of closing the viewer.
    var isZoomed = false

    private let timeline: RemoteTimeline
    private var playerSubscriptions: Set<AnyCancellable> = []

    init(timeline: RemoteTimeline, position: IndexPath) {
        self.timeline = timeline
        self.position = position
        open(position)
    }

    func open(_ position: IndexPath) {
        stopVideo()
        self.position = position
        isZoomed = false
        asset = timeline.asset(at: position)
        if asset?.isImage == false { playVideo() }
    }

    /// The page finished loading a month that was missing when it opened.
    func pageResolved(_ position: IndexPath, asset: RemoteAsset) {
        guard position == self.position, self.asset == nil else { return }
        self.asset = asset
        if !asset.isImage { playVideo() }
    }

    func playVideo() {
        stopVideo()
        guard let asset,
              let video = RemoteImageLoader.shared.videoAsset(for: asset, connection: timeline.currentConnection) else {
            videoPhase = .failed
            return
        }
        let item = AVPlayerItem(asset: video)
        let player = AVPlayer(playerItem: item)
        videoPhase = .loading(progress: nil)

        item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] status in
            guard status == .failed else { return }
            logError("Server video failed to play: \(item.error?.localizedDescription ?? "unknown")", category: .api)
            self?.stopVideo()
            self?.videoPhase = .failed
        }.store(in: &playerSubscriptions)

        player.publisher(for: \.timeControlStatus).dropFirst().receive(on: DispatchQueue.main).sink { [weak self] status in
            self?.videoPhase = status == .waitingToPlayAtSpecifiedRate ? .loading(progress: nil) : .loaded
        }.store(in: &playerSubscriptions)

        NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player] _ in
                player?.seek(to: .zero)
                self?.isPlaying = false
                self?.isChromeVisible = true
            }.store(in: &playerSubscriptions)

        self.player = player
        isPlaying = true
        player.play()
    }

    func stopVideo() {
        playerSubscriptions.removeAll()
        player?.pause()
        player = nil
        isPlaying = false
        videoPhase = .loaded
    }
}

// MARK: - Pager

private struct RemotePager: UIViewControllerRepresentable {
    let timeline: RemoteTimeline
    let viewer: RemoteViewerState
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(pager: self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(
            transitionStyle: .scroll, navigationOrientation: .horizontal, options: [.interPageSpacing: 20]
        )
        controller.view.backgroundColor = .clear
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        controller.setViewControllers([context.coordinator.page(at: viewer.position)], direction: .forward, animated: false)

        let swipeDown = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSwipeDown))
        swipeDown.direction = .down
        swipeDown.delegate = context.coordinator
        controller.view.addGestureRecognizer(swipeDown)
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        context.coordinator.pager = self
    }

    final class Page: UIHostingController<RemoteAssetPage> {
        let position: IndexPath

        init(position: IndexPath, rootView: RemoteAssetPage) {
            self.position = position
            super.init(rootView: rootView)
            view.backgroundColor = .clear
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var pager: RemotePager

        init(pager: RemotePager) {
            self.pager = pager
        }

        func page(at position: IndexPath) -> Page {
            Page(position: position, rootView: RemoteAssetPage(
                timeline: pager.timeline, viewer: pager.viewer, position: position
            ))
        }

        private func page(from controller: UIViewController, step: Int) -> UIViewController? {
            guard let current = controller as? Page else { return nil }
            return pager.timeline.position(from: current.position, step: step).map(page(at:))
        }

        func pageViewController(_ controller: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            page(from: viewController, step: -1)
        }

        func pageViewController(_ controller: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            page(from: viewController, step: 1)
        }

        func pageViewController(
            _ controller: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            guard completed, let page = controller.viewControllers?.first as? Page else { return }
            pager.viewer.open(page.position)
        }

        @objc func handleSwipeDown() {
            pager.onClose()
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            !pager.viewer.isZoomed
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

// MARK: - Page

private struct RemoteAssetPage: View {
    let timeline: RemoteTimeline
    @ObservedObject var viewer: RemoteViewerState
    let position: IndexPath

    @State private var asset: RemoteAsset?
    @State private var preview = PhotoPreviewState()
    @State private var photoSize = CGSize.zero
    @State private var isZoomed = false
    /// Recreates the scroll view, which returns it to the whole photo.
    @State private var zoomGeneration = 0
    @State private var attempt = 0

    private var isOpen: Bool { viewer.position == position }

    var body: some View {
        ZStack {
            if let asset {
                if asset.isImage { photo(asset) } else { video }
            }
            MediaLoadBadge(phase: phase) {
                if preview.phase == .loaded { viewer.playVideo() } else { attempt += 1 }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: preview.image == nil ? .center : .bottomTrailing)
        }
        .ignoresSafeArea()
        .task(id: attempt) { await load() }
        .task(id: isZoomed) { if isZoomed { await loadFullSize() } }
        .onChange(of: isZoomed) { _, isZoomed in
            if isOpen { viewer.isZoomed = isZoomed }
        }
        .onChange(of: isOpen) { _, isOpen in
            guard !isOpen, isZoomed else { return }
            isZoomed = false
            zoomGeneration += 1
        }
    }

    private var phase: MediaLoadPhase {
        guard isOpen, asset?.isImage == false, preview.phase == .loaded else { return preview.phase }
        return viewer.videoPhase
    }

    private func photo(_ asset: RemoteAsset) -> some View {
        ZoomableImageView(
            image: preview.image,
            photoIdentifier: asset.id,
            photoSize: photoSize,
            isLive: false,
            livePhoto: nil,
            isLivePlaying: .constant(false),
            isZoomed: $isZoomed,
            onSingleTap: toggleChrome
        )
        .id(zoomGeneration)
        .accessibilityElement()
        .accessibilityLabel(asset.accessibilityTitle)
        .accessibilityAddTraits(.isImage)
    }

    private var video: some View {
        ZStack {
            // The poster stays below the player, whose layer is clear until its first frame.
            if let image = preview.image {
                Image(uiImage: image).resizable().scaledToFit()
            }
            NativeVideoPlayerView(player: isOpen ? viewer.player : nil, onTap: toggleChrome)
        }
    }

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) { viewer.isChromeVisible.toggle() }
    }

    // MARK: Loading

    private func load() async {
        preview.startLoading()
        await timeline.loadMonth(position.section)
        guard !Task.isCancelled else { return }
        guard let asset = timeline.asset(at: timeline.nearestPosition(to: position)) else {
            preview.finish(with: nil)
            return
        }
        if self.asset == nil {
            photoSize = CGSize(width: asset.ratio * 1000, height: 1000)
            preview = PhotoPreviewState(
                placeholder: RemoteImageLoader.shared.cachedThumbnail(for: asset), photoSize: photoSize
            )
            self.asset = asset
            viewer.pageResolved(position, asset: asset)
        }

        let image = await image(of: asset, size: .preview)
        guard !Task.isCancelled else { return }
        // The listed ratio is missing for files the server could not measure.
        if let image { photoSize = image.size }
        preview.finish(with: image)
    }

    private func loadFullSize() async {
        guard let asset, preview.phase == .loaded else { return }
        let image = await image(of: asset, size: .fullsize)
        guard !Task.isCancelled, let image else { return }
        preview.finish(with: image)
    }

    private func image(of asset: RemoteAsset, size: RemoteImageLoader.Size) async -> UIImage? {
        do {
            return try await RemoteImageLoader.shared.image(for: asset, size: size, connection: timeline.currentConnection)
        } catch {
            if !Task.isCancelled {
                logWarning("Server photo failed to load (\(size.rawValue)): \(error.localizedDescription)", category: .api)
            }
            return nil
        }
    }
}
