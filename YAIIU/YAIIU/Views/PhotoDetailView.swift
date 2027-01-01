import SwiftUI
import Photos
import PhotosUI
import CoreLocation
import AVKit
import AVFoundation
import UIKit
import MapKit

// MARK: - ZoomableScrollView

final class ZoomableScrollView: UIScrollView, UIScrollViewDelegate, UIGestureRecognizerDelegate, PHLivePhotoViewDelegate {
    private let imageView = UIImageView()
    /// Created on first playback; lives inside the image view so it follows the zoom.
    private var livePhotoView: PHLivePhotoView?
    private var isLivePhotoPlaying = false
    private var interactivePanGesture: UIPanGestureRecognizer!
    private var livePressGesture: UILongPressGestureRecognizer!
    
    /// Reports crossing into or out of a zoomed state, not every pinch frame.
    var onZoomedChanged: ((Bool) -> Void)?
    var onSingleTap: (() -> Void)?
    var onDragChanged: ((CGPoint) -> Void)?
    var onDragEnded: ((CGPoint, CGPoint) -> Void)?
    /// True when a press on a Live Photo starts, false when it is released.
    var onLivePress: ((Bool) -> Void)?
    var onLivePlaybackEnded: (() -> Void)?
    
    private var photoIdentifier: String?
    private var photoSize: CGSize = .zero
    private var lastLayoutBounds: CGSize = .zero
    private var isZoomed = false
    
    override init(frame: CGRect) {
        super.init(frame: frame)
        setupScrollView()
        setupImageView()
        setupGestures()
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    private func setupScrollView() {
        delegate = self
        minimumZoomScale = 1.0
        maximumZoomScale = 4.0
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        bounces = true
        bouncesZoom = true
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .normal
        isScrollEnabled = true
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }
    
    private func setupImageView() {
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        imageView.backgroundColor = .clear
        addSubview(imageView)
    }
    
    private func setupGestures() {
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
        
        interactivePanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleInteractivePan(_:)))
        interactivePanGesture.delegate = self
        addGestureRecognizer(interactivePanGesture)
        // At the edge of a zoomed photo both pans could start; paging goes first.
        panGestureRecognizer.require(toFail: interactivePanGesture)
        
        livePressGesture = UILongPressGestureRecognizer(target: self, action: #selector(handleLivePress(_:)))
        livePressGesture.minimumPressDuration = 0.3
        livePressGesture.isEnabled = false
        addGestureRecognizer(livePressGesture)
    }
    
    // MARK: - UIGestureRecognizerDelegate
    
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === interactivePanGesture {
            if zoomScale <= 1.0 { return true }
            guard interactivePanGesture.numberOfTouches == 1 else { return false }
            return canPage(draggingWith: interactivePanGesture.velocity(in: self))
        }
        return true
    }
    
    /// A zoomed photo pans until its edge is reached; dragging further out from
    /// there turns the page.
    func canPage(draggingWith velocity: CGPoint) -> Bool {
        guard abs(velocity.x) > abs(velocity.y) else { return false }
        let maxOffsetX = contentSize.width - bounds.width
        return velocity.x > 0 ? contentOffset.x <= 1 : contentOffset.x >= maxOffsetX - 1
    }
    
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }
    
    @objc private func handleInteractivePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        
        switch gesture.state {
        case .changed:
            onDragChanged?(translation)
        case .ended, .cancelled:
            let velocity = gesture.velocity(in: self)
            onDragEnded?(translation, velocity)
        default:
            break
        }
    }
    
    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if zoomScale > 1.0 {
            setZoomScale(1.0, animated: true)
        } else {
            let location = gesture.location(in: imageView)
            let zoomRect = calculateZoomRect(scale: 2.0, center: location)
            zoom(to: zoomRect, animated: true)
        }
    }
    
    @objc private func handleSingleTap() {
        onSingleTap?()
    }
    
    @objc private func handleLivePress(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            onLivePress?(true)
        case .ended, .cancelled:
            onLivePress?(false)
        default:
            break
        }
    }
    
    private func calculateZoomRect(scale: CGFloat, center: CGPoint) -> CGRect {
        let size = CGSize(
            width: bounds.width / scale,
            height: bounds.height / scale
        )
        let origin = CGPoint(
            x: center.x - size.width / 2,
            y: center.y - size.height / 2
        )
        return CGRect(origin: origin, size: size)
    }
    
    // MARK: - UIScrollViewDelegate
    
    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        return imageView
    }
    
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageView()
        let zoomed = scrollView.zoomScale > 1.05
        guard zoomed != isZoomed else { return }
        isZoomed = zoomed
        onZoomedChanged?(zoomed)
    }
    
    private func centerImageView() {
        let boundsSize = bounds.size
        var frameToCenter = imageView.frame
        
        if frameToCenter.size.width < boundsSize.width {
            frameToCenter.origin.x = (boundsSize.width - frameToCenter.size.width) / 2
        } else {
            frameToCenter.origin.x = 0
        }
        
        if frameToCenter.size.height < boundsSize.height {
            frameToCenter.origin.y = (boundsSize.height - frameToCenter.size.height) / 2
        } else {
            frameToCenter.origin.y = 0
        }
        
        imageView.frame = frameToCenter
    }
    
    // MARK: - Public
    
    /// Layout follows the photo's own size, so a sharper copy of the same photo
    /// keeps the user's zoom and position, and a square-cropped thumbnail already
    /// sits where the full photo will appear.
    func display(_ image: UIImage?, photoIdentifier: String, photoSize: CGSize) {
        if imageView.image !== image { imageView.image = image }
        guard photoIdentifier != self.photoIdentifier || photoSize != self.photoSize else { return }
        self.photoIdentifier = photoIdentifier
        self.photoSize = photoSize
        layoutPhoto()
    }
    
    func updateLivePhoto(_ livePhoto: PHLivePhoto?, isLive: Bool, isPlaying: Bool) {
        livePressGesture.isEnabled = isLive
        if livePhotoView?.livePhoto !== livePhoto {
            let view = livePhotoView ?? makeLivePhotoView()
            view.stopPlayback()
            view.isHidden = true
            view.livePhoto = livePhoto
            isLivePhotoPlaying = false
        }
        guard livePhoto != nil, let livePhotoView, isPlaying != isLivePhotoPlaying else { return }
        isLivePhotoPlaying = isPlaying
        if isPlaying {
            livePhotoView.isHidden = false
            livePhotoView.startPlayback(with: .full)
        } else {
            livePhotoView.stopPlayback()
        }
    }
    
    private func makeLivePhotoView() -> PHLivePhotoView {
        let view = PHLivePhotoView(frame: imageView.bounds)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.contentMode = .scaleAspectFit
        view.isUserInteractionEnabled = false
        view.delegate = self
        imageView.addSubview(view)
        livePhotoView = view
        return view
    }
    
    func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        // The still below may be a sharper zoom-quality image.
        livePhotoView.isHidden = true
        isLivePhotoPlaying = false
        onLivePlaybackEnded?()
    }
    
    private func layoutPhoto() {
        zoomScale = 1.0
        contentOffset = .zero
        let boundsSize = bounds.size
        lastLayoutBounds = boundsSize
        
        guard boundsSize.width > 0 && boundsSize.height > 0 else { return }
        guard photoSize.width > 0 && photoSize.height > 0 else { return }
        
        let widthRatio = boundsSize.width / photoSize.width
        let heightRatio = boundsSize.height / photoSize.height
        let fitScale = min(widthRatio, heightRatio)
        
        let scaledWidth = photoSize.width * fitScale
        let scaledHeight = photoSize.height * fitScale
        
        let frame = CGRect(
            x: (boundsSize.width - scaledWidth) / 2,
            y: (boundsSize.height - scaledHeight) / 2,
            width: scaledWidth,
            height: scaledHeight
        )
        
        imageView.frame = frame
        contentSize = frame.size
    }
    
    func resetZoom(animated: Bool = true) {
        if animated {
            UIView.animate(withDuration: 0.3, delay: 0, options: .curveEaseInOut) {
                self.zoomScale = 1.0
                self.centerImageView()
            }
        } else {
            zoomScale = 1.0
            centerImageView()
        }
    }
    
    func getCurrentScale() -> CGFloat {
        return zoomScale
    }
    
    override func layoutSubviews() {
        super.layoutSubviews()
        // Bounds change on device rotation.
        if lastLayoutBounds != bounds.size {
            layoutPhoto()
        }
    }
}

// MARK: - NativeVideoPlayerView

/// Custom video player using AVPlayerLayer for native rendering performance.
/// Provides minimal controls that match the photo viewer aesthetic.
final class VideoPlayerUIView: UIView {
    var onTap: (() -> Void)?
    var onDragChanged: ((CGPoint) -> Void)?
    var onDragEnded: ((CGPoint, CGPoint) -> Void)?
    
    private var interactivePanGesture: UIPanGestureRecognizer!
    
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        setupGestures()
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override class var layerClass: AnyClass {
        AVPlayerLayer.self
    }
    
    private var videoPlayerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }
    
    private func setupGestures() {
        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        addGestureRecognizer(tapGesture)
        
        interactivePanGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(interactivePanGesture)
    }
    
    @objc private func handleTap() {
        onTap?()
    }
    
    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        
        switch gesture.state {
        case .changed:
            onDragChanged?(translation)
        case .ended, .cancelled:
            let velocity = gesture.velocity(in: self)
            onDragEnded?(translation, velocity)
        default:
            break
        }
    }
    
    func setPlayer(_ player: AVPlayer?) {
        videoPlayerLayer.player = player
        videoPlayerLayer.videoGravity = .resizeAspect
    }
    
    override func layoutSubviews() {
        super.layoutSubviews()
        videoPlayerLayer.frame = bounds
    }
}

/// SwiftUI wrapper for the native video player view.
struct NativeVideoPlayerView: UIViewRepresentable {
    let player: AVPlayer?
    var onTap: (() -> Void)?
    var onDragChanged: ((CGPoint) -> Void)?
    var onDragEnded: ((CGPoint, CGPoint) -> Void)?
    
    func makeUIView(context: Context) -> VideoPlayerUIView {
        let view = VideoPlayerUIView()
        view.onTap = onTap
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
        return view
    }
    
    func updateUIView(_ uiView: VideoPlayerUIView, context: Context) {
        uiView.setPlayer(player)
        uiView.onTap = onTap
        uiView.onDragChanged = onDragChanged
        uiView.onDragEnded = onDragEnded
    }
}

// MARK: - AirPlayButton

/// UIKit wrapper for AVRoutePickerView to enable AirPlay functionality.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let routePickerView = AVRoutePickerView()
        routePickerView.tintColor = .white
        routePickerView.activeTintColor = .systemBlue
        routePickerView.prioritizesVideoDevices = true
        return routePickerView
    }
    
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - VideoControlsOverlay

/// Playback controls overlay with skip, speed, and AirPlay support.
struct VideoControlsOverlay: View {
    let player: AVPlayer
    let duration: TimeInterval
    @Binding var isPlaying: Bool
    @Binding var isVisible: Bool
    
    @State private var currentTime: TimeInterval = 0
    @State private var isSeeking: Bool = false
    @State private var hideTimer: Timer?
    @State private var timeObserver: Any?
    @State private var playbackRate: Float = 1.0
    
    private let skipInterval: TimeInterval = 5
    private let availableSpeeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    
    private var progress: Double {
        guard duration > 0 else { return 0 }
        return currentTime / duration
    }
    
    var body: some View {
        ZStack {
            // Gradient overlays for control visibility
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [.black.opacity(0.3), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 80)
                
                Spacer()
                
                LinearGradient(
                    colors: [.clear, .black.opacity(0.5)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 120)
            }
            .allowsHitTesting(false)
            
            VStack {
                // Top bar with AirPlay and speed
                topControlsBar
                
                Spacer()
                
                // Center playback controls
                centerControls
                
                Spacer()
                
                // Bottom bar with progress and time
                bottomControlsBar
            }
        }
        .opacity(isVisible ? 1 : 0)
        .animation(.easeInOut(duration: 0.2), value: isVisible)
        .onAppear {
            setupTimeObserver()
            scheduleHide()
        }
        .onDisappear {
            hideTimer?.invalidate()
            if let observer = timeObserver {
                player.removeTimeObserver(observer)
                timeObserver = nil
            }
        }
        .onChange(of: isVisible) { _, visible in
            if visible { scheduleHide() }
        }
    }
    
    // MARK: - Top Controls
    
    private var topControlsBar: some View {
        HStack {
            Spacer()
            
            Menu {
                Picker(L10n.PhotoDetail.speed, selection: Binding(
                    get: { playbackRate },
                    set: { setPlaybackRate($0) }
                )) {
                    ForEach(availableSpeeds, id: \.self) { speed in
                        Text(verbatim: formatSpeed(speed)).tag(speed)
                    }
                }
            } label: {
                Label(formatSpeed(playbackRate), systemImage: "speedometer")
                    .labelStyle(.titleAndIcon)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 36)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .environment(\.colorScheme, .dark)
            .accessibilityLabel(L10n.PhotoDetail.speed)
            .accessibilityValue(formatSpeed(playbackRate))
            
            // AirPlay button
            AirPlayButton()
                .frame(width: 36, height: 36)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
    
    // MARK: - Center Controls
    
    private var centerControls: some View {
        HStack(spacing: 48) {
            // Skip backward
            Button {
                skipBackward()
                scheduleHide()
            } label: {
                Image(systemName: "gobackward.5")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundColor(.white)
                    .frame(width: 60, height: 60)
                    .contentShape(Circle())
            }
            .accessibilityLabel(L10n.PhotoDetail.skipBack)
            
            // Play/Pause
            Button {
                togglePlayback()
                scheduleHide()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 44, weight: .medium))
                    .foregroundColor(.white)
                    .frame(width: 72, height: 72)
                    .contentShape(Circle())
                    .contentTransition(.symbolEffect(.replace))
            }
            .accessibilityLabel(isPlaying ? L10n.PhotoDetail.pause : L10n.PhotoDetail.play)
            
            // Skip forward
            Button {
                skipForward()
                scheduleHide()
            } label: {
                Image(systemName: "goforward.5")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundColor(.white)
                    .frame(width: 60, height: 60)
                    .contentShape(Circle())
            }
            .accessibilityLabel(L10n.PhotoDetail.skipForward)
        }
    }
    
    // MARK: - Bottom Controls
    
    private var bottomControlsBar: some View {
        VStack(spacing: 8) {
            progressSlider
                .padding(.horizontal, 16)
            
            HStack {
                Text(formatTime(currentTime))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.9))
                
                Spacer()
                
                Text("-" + formatTime(duration - currentTime))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.9))
            }
            .padding(.horizontal, 20)
        }
        .padding(.bottom, 16)
    }
    
    // MARK: - Progress Slider
    
    private var progressSlider: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                // Track background
                Capsule()
                    .fill(Color.white.opacity(0.3))
                    .frame(height: 4)
                
                // Progress fill
                Capsule()
                    .fill(Color.white)
                    .frame(width: max(0, geometry.size.width * progress), height: 4)
                
                // Thumb indicator (enlarged when seeking)
                Circle()
                    .fill(Color.white)
                    .frame(width: isSeeking ? 16 : 8, height: isSeeking ? 16 : 8)
                    .offset(x: max(0, geometry.size.width * progress - (isSeeking ? 8 : 4)))
                    .animation(.easeOut(duration: 0.15), value: isSeeking)
            }
            .frame(height: 24)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isSeeking = true
                        cancelHideTimer()
                        let fraction = max(0, min(1, value.location.x / geometry.size.width))
                        currentTime = duration * fraction
                        // Seek while scrubbing for real-time preview
                        let seekTime = CMTime(seconds: currentTime, preferredTimescale: 600)
                        player.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                    .onEnded { _ in
                        isSeeking = false
                        scheduleHide()
                    }
            )
        }
        .frame(height: 24)
        .accessibilityElement()
        .accessibilityLabel(L10n.PhotoDetail.position)
        .accessibilityValue(formatTime(currentTime))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: skipForward()
            case .decrement: skipBackward()
            @unknown default: break
            }
        }
    }
    
    // MARK: - Actions
    
    private func togglePlayback() {
        if isPlaying {
            player.pause()
        } else {
            player.play()
            player.rate = playbackRate
        }
        isPlaying.toggle()
    }
    
    private func skipForward() {
        let newTime = min(currentTime + skipInterval, duration)
        let seekTime = CMTime(seconds: newTime, preferredTimescale: 600)
        player.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = newTime
    }
    
    private func skipBackward() {
        let newTime = max(currentTime - skipInterval, 0)
        let seekTime = CMTime(seconds: newTime, preferredTimescale: 600)
        player.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = newTime
    }
    
    private func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        if isPlaying {
            player.rate = rate
        }
    }
    
    // MARK: - Time Observer
    
    private func setupTimeObserver() {
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [self] time in
            guard !isSeeking else { return }
            currentTime = time.seconds
        }
    }
    
    private func scheduleHide() {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { _ in
            if isPlaying && !UIAccessibility.isVoiceOverRunning {
                withAnimation {
                    isVisible = false
                }
            }
        }
    }
    
    private func cancelHideTimer() {
        hideTimer?.invalidate()
    }
    
    // MARK: - Formatting
    
    private func formatTime(_ seconds: TimeInterval) -> String {
        let totalSeconds = Int(max(0, seconds))
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        if mins >= 60 {
            let hours = mins / 60
            let remainingMins = mins % 60
            return String(format: "%d:%02d:%02d", hours, remainingMins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
    
    private func formatSpeed(_ rate: Float) -> String {
        "\(rate.formatted())×"
    }
}

// MARK: - ZoomableImageView
struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage?
    let photoIdentifier: String
    let photoSize: CGSize
    let isLive: Bool
    let livePhoto: PHLivePhoto?
    @Binding var isLivePlaying: Bool
    @Binding var isZoomed: Bool
    var onSingleTap: (() -> Void)?
    var onLivePress: ((Bool) -> Void)?
    var onDragChanged: ((CGPoint) -> Void)?
    var onDragEnded: ((CGPoint, CGPoint) -> Void)?
    
    func makeUIView(context: Context) -> ZoomableScrollView {
        let scrollView = ZoomableScrollView()
        scrollView.onZoomedChanged = { zoomed in
            // Layout can reset the zoom during a SwiftUI update.
            DispatchQueue.main.async {
                isZoomed = zoomed
            }
        }
        scrollView.onLivePlaybackEnded = {
            DispatchQueue.main.async {
                isLivePlaying = false
            }
        }
        return scrollView
    }
    
    func updateUIView(_ uiView: ZoomableScrollView, context: Context) {
        uiView.display(image, photoIdentifier: photoIdentifier, photoSize: photoSize)
        uiView.updateLivePhoto(livePhoto, isLive: isLive, isPlaying: isLivePlaying)
        uiView.onSingleTap = onSingleTap
        uiView.onLivePress = onLivePress
        uiView.onDragChanged = onDragChanged
        uiView.onDragEnded = onDragEnded
    }
}

// MARK: - Paging

/// Horizontal page position. Only the moving pages observe it, so a swipe does not
/// re-evaluate the whole viewer on every frame.
private final class PagePosition: ObservableObject {
    @Published var x: CGFloat = 0
}

private struct PageOffset: ViewModifier {
    @ObservedObject var position: PagePosition

    func body(content: Content) -> some View {
        content.offset(x: position.x)
    }
}

/// Adjacent photo, mounted only while it is sliding into view.
private struct NeighborPage: View {
    @ObservedObject var position: PagePosition
    let step: Int
    let distance: CGFloat
    let image: UIImage

    var body: some View {
        if position.x * CGFloat(step) < 0 {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(x: position.x + CGFloat(step) * distance)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Top Bar

private struct TopBarButton: View {
    let title: String
    let symbol: String
    var isBusy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if isBusy {
                    ProgressView()
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!isBusy)
        .floatingCapsule()
        .accessibilityLabel(title)
        .accessibilityValue(isBusy ? L10n.PhotoDetail.loading : "")
    }
}

/// Uploads the open photo, or saves it to this device when only the server has it.
private struct TransferButton: View {
    let item: LibraryItem
    let onSaved: (RemoteAsset, String) -> Void

    @EnvironmentObject private var settingsManager: SettingsManager
    @EnvironmentObject private var uploadManager: UploadManager
    @ObservedObject private var hashManager = HashManager.shared
    @ObservedObject private var saver = ServerPhotoSaver.shared
    /// Uploaded or saved since the viewer was opened; these show a confirmation.
    @State private var transferred: Set<String> = []
    @State private var problemTitle = ""
    @State private var problemMessage = ""
    @State private var isShowingProblem = false

    private var queuedItem: UploadItem? {
        guard let identifier = item.localAsset?.localIdentifier else { return nil }
        return uploadManager.uploadQueue.first { $0.localIdentifier == identifier }
    }

    var body: some View {
        let queuedItem = queuedItem
        ZStack {
            switch item {
            case .local(let asset): uploadButton(for: asset, queued: queuedItem)
            case .server(let asset): saveButton(for: asset)
            }
        }
        .onChange(of: queuedItem?.status) { _, status in
            guard status == .failed, let queuedItem,
                  transferred.remove(queuedItem.localIdentifier) != nil else { return }
            showProblem(L10n.UploadProgress.failedCount(1), message: queuedItem.errorMessage ?? "")
        }
        .alert(problemTitle, isPresented: $isShowingProblem) {
            Button(L10n.Import.alertOk, role: .cancel) { }
        } message: {
            Text(problemMessage)
        }
    }

    private func showProblem(_ title: String, message: String) {
        problemTitle = title
        problemMessage = message
        isShowingProblem = true
    }

    @ViewBuilder
    private func uploadButton(for asset: PHAsset, queued: UploadItem?) -> some View {
        let identifier = asset.localIdentifier
        let status = hashManager.syncStatusCache[identifier] ?? .pending
        let isRunning = uploadManager.isUploading && queued != nil && queued?.status != .failed
        if status != .uploaded, isRunning || status == .notUploaded || status == .error {
            TopBarButton(
                title: L10n.PhotoGrid.confirmUpload, symbol: PhotoSyncStatus.notUploaded.symbolName, isBusy: isRunning
            ) {
                transferred.insert(identifier)
                if queued == nil {
                    uploadManager.uploadAssets([asset])
                } else {
                    // Also continues a paused queue.
                    uploadManager.retryFailedItems()
                }
            }
        } else if transferred.contains(identifier) {
            confirmation(L10n.SyncStatus.uploaded)
        }
    }

    @ViewBuilder
    private func saveButton(for asset: RemoteAsset) -> some View {
        if transferred.contains(asset.serverId) {
            confirmation(L10n.PhotoDetail.saved)
        } else {
            TopBarButton(
                title: L10n.PhotoDetail.save, symbol: RemoteAsset.symbolName,
                isBusy: saver.running.contains(asset.id)
            ) {
                save(asset)
            }
        }
    }

    private func confirmation(_ title: String) -> some View {
        TopBarButton(title: title, symbol: PhotoSyncStatus.uploaded.symbolName) { }
            .allowsHitTesting(false)
            .accessibilityRemoveTraits([.isButton, .isSelected])
    }

    private func save(_ asset: RemoteAsset) {
        Task {
            do {
                let identifier = try await saver.save(asset, connection: settingsManager.remoteConnection)
                transferred.formUnion([asset.serverId, identifier])
                onSaved(asset, identifier)
            } catch {
                logError("Server photo could not be saved: \(error)", category: .app)
                showProblem(L10n.PhotoDetail.saveFailed, message: UserFacingError.message(for: error, context: .upload))
            }
        }
    }
}

// MARK: - PhotoDetailView
struct PhotoDetailView: View {
    @EnvironmentObject private var settingsManager: SettingsManager
    let photoLibraryManager: PhotoLibraryManager
    let displayIndices: [Int]?
    /// Order of a filtered grid; nil follows the unfiltered one as it changes.
    let displayTimeline: LibraryTimeline?
    let displayIndexGeneration: Int?
    /// Size the grid cached its thumbnails at, reused as instant placeholders.
    let thumbnailTargetSize: CGSize
    let cellLocator: GridCellLocator
    @Binding var isPresented: Bool
    
    @State private var currentIndex: Int
    @State private var currentItem: LibraryItem?
    @State private var currentContentRevision: PhotoAssetContentRevision?
    @State private var preview = PhotoPreviewState()
    /// Grid cell the photo grows out of and shrinks back into; nil only fades.
    @State private var cellFrame: CGRect?
    @State private var isExpanded = false
    @State private var offset: CGSize = .zero
    @State private var isZoomed = false
    @State private var dragProgress: CGFloat = 0
    @State private var imageRequestID: PHImageRequestID?
    @State private var serverImageTask: Task<Void, Never>?
    /// The zoom-quality image is requested only once the user zooms in.
    @State private var didRequestZoomResolution = false
    /// Asset content generation whose panel-only details (place name, EXIF) were requested.
    @State private var panelDetailsGeneration: Int?
    @State private var imageLoadGeneration = 0
    @State private var assetContentGeneration = 0
    
    @State private var player: AVPlayer?
    @State private var videoRequestID: PHImageRequestID?
    @State private var videoPhase = MediaLoadPhase.loaded
    @State private var isVideoBuffering = false
    @State private var playerStatusObservation: NSKeyValueObservation?
    @State private var playerItemObservation: NSKeyValueObservation?
    @State private var isVideoPlaying: Bool = false
    @State private var playerEndObserver: NSObjectProtocol?
    @State private var showVideoControls: Bool = true
    
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverEnabled
    /// The user's choice for photos, kept while swiping. Videos follow their controls.
    @State private var isPhotoChromeHidden = false
    
    /// Requested only when the user plays it, so browsing never downloads the video part.
    @State private var livePhoto: PHLivePhoto?
    @State private var livePhotoRequestID: PHLivePhotoRequestID?
    @State private var livePhotoPhase = MediaLoadPhase.loaded
    @State private var isLivePlaying = false
    
    @State private var infoPanelProgress: CGFloat = 0
    /// The panel's content is built on first use, not while the photo is opening.
    @State private var isInfoPanelMounted = false
    @State private var isInfoPanelScrollAtTop = true
    @State private var infoPanelOverscroll: CGFloat = 0
    @State private var isDraggingInfoPanel = false
    @State private var infoPanelDragBaseline: CGFloat = 0
    private static let infoPanelScrollSpace = "infoPanelScroll"
    @State private var location: CLLocation?
    @State private var locationName: String?
    @State private var cameraInfo: String?
    @State private var lensSummary: String?
    @State private var exifItems: [String] = []
    @State private var panelMetadataTask: Task<Void, Never>?
    @State private var isExifLoaded = false
    @State private var fileName: String?
    @State private var fileSize: Int64?
    @State private var isFileInfoLoaded = false
    @State private var didServerDetailsFail = false
    @State private var pagePosition = PagePosition()
    /// Adjacent photos keyed by step (-1 previous, 1 next), shown while swiping.
    @State private var neighborPreviews: [Int: NeighborPreview] = [:]
    @State private var neighborRequestIDs: [PHImageRequestID] = []
    @State private var neighborTasks: [Task<Void, Never>] = []
    /// Adjacent photos whose full image is only in iCloud or on the server and not yet requested.
    @State private var cloudNeighbors: [Int: LibraryItem] = [:]
    @State private var isPaging = false
    @State private var currentDragMode: DragMode = .none
    /// Local identifiers of server photos saved since the viewer was opened.
    @State private var savedCopies: [UUID: String] = [:]
    
    private struct NeighborPreview {
        let itemId: String
        let image: UIImage
    }

    private static let pageSpacing: CGFloat = 20

    private enum DragMode {
        case none
        case horizontal
        case openPanel
        case closePanel
        case dismiss
    }
    
    /// Downsample large originals to a safe zoom preview size.
    /// Requesting PHImageManagerMaximumSize can decode 40–50MP RAW photos at once.
    private static let maxDisplayImageDimension: CGFloat = 4096
    /// Unzoomed viewing needs only the screen's pixel size; a 4096 px decode is
    /// ~50 MB per photo and dominated detail-view memory while swiping.
    private static var screenImageDimension: CGFloat {
        let bounds = UIScreen.main.bounds
        return max(bounds.width, bounds.height) * UIScreen.main.scale
    }

    private let dismissThreshold: CGFloat = 150
    private let horizontalSwipeThreshold: CGFloat = 80
    
    /// Fixed per device so the panel and photo keep the same size across assets.
    private func infoPanelHeight(for geometry: GeometryProxy) -> CGFloat {
        let ratio: CGFloat
        if UIDevice.current.userInterfaceIdiom == .phone {
            ratio = 0.72
        } else if geometry.size.width > geometry.size.height {
            ratio = 0.64
        } else {
            ratio = 0.53
        }
        return geometry.size.height * ratio
    }
    
    private var timeline: LibraryTimeline { displayTimeline ?? photoLibraryManager.timeline }

    private var totalCount: Int { timeline.count }

    /// Nil while a photo that is only on the server is open.
    private var currentAsset: PHAsset? { currentItem?.localAsset }

    /// Filtered positions survive content-only updates, but stop navigation as
    /// soon as structural changes invalidate them. Unfiltered detail waits for
    /// its identifier snapshot when structural changes move those positions.
    private var isNavigationIndexReady: Bool {
        if displayIndices != nil {
            return displayIndexGeneration == photoLibraryManager.assetIndexGeneration
        }
        return displayIndexGeneration == photoLibraryManager.assetIndexGeneration ||
            photoLibraryManager.orderedIdentifiersGeneration == photoLibraryManager.assetFetchGeneration
    }
    
    private func item(at index: Int) -> LibraryItem? {
        switch timeline[index] {
        case .server(let asset):
            return .server(asset)
        case .local(let localIndex):
            var actualIndex = localIndex
            if let indices = displayIndices, localIndex < indices.count {
                actualIndex = indices[localIndex]
            }
            return photoLibraryManager.asset(at: actualIndex).map(LibraryItem.local)
        }
    }
    
    private var isInfoPanelVisible: Bool {
        infoPanelProgress > 0
    }
    
    private var isChromeVisible: Bool {
        if isInfoPanelVisible || isVoiceOverEnabled { return true }
        return currentItem?.isVideo == true ? showVideoControls : !isPhotoChromeHidden
    }
    
    init(photoLibraryManager: PhotoLibraryManager, displayIndices: [Int]?, displayTimeline: LibraryTimeline?, displayIndexGeneration: Int?, initialIndex: Int, thumbnailTargetSize: CGSize, cellLocator: GridCellLocator, isPresented: Binding<Bool>) {
        self.photoLibraryManager = photoLibraryManager
        self.displayIndices = displayIndices
        self.displayTimeline = displayTimeline
        self.displayIndexGeneration = displayIndexGeneration
        self.thumbnailTargetSize = thumbnailTargetSize
        self.cellLocator = cellLocator
        self._isPresented = isPresented
        self._currentIndex = State(initialValue: initialIndex)
    }
    
    private func computedPhotoOffset(for geometry: GeometryProxy) -> CGFloat {
        -(infoPanelHeight(for: geometry) / 2) * infoPanelProgress
    }
    
    private func infoPanelCurrentOffset(for geometry: GeometryProxy) -> CGFloat {
        infoPanelHeight(for: geometry) * (1 - infoPanelProgress)
    }
    
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                    .opacity(1.0 - (dragProgress * 0.5))
                    .ignoresSafeArea()
                
                if let currentItem {
                    zoomedToCell(photoContent(geometry: geometry), item: currentItem, page: geometry.frame(in: .global))
                        .offset(y: computedPhotoOffset(for: geometry))
                        .offset(offset)

                    ForEach([-1, 1], id: \.self) { step in
                        if let neighbor = neighborPreviews[step] {
                            NeighborPage(
                                position: pagePosition, step: step,
                                distance: geometry.size.width + Self.pageSpacing, image: neighbor.image
                            )
                        }
                    }
                    .offset(y: computedPhotoOffset(for: geometry))
                } else {
                    ProgressView()
                        .scaleEffect(1.5)
                        .tint(.white)
                }
                
                loadBadge
                
                topBar
                
                infoPanelView(geometry: geometry)
            }
        }
        .statusBar(hidden: true)
        .persistentSystemOverlays(isChromeVisible ? .automatic : .hidden)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, dismissViewer)
        .accessibilityAction(named: L10n.PhotoDetail.previous) {
            if canNavigateToPrevious { showNeighbor(-1) }
        }
        .accessibilityAction(named: L10n.PhotoDetail.next) {
            if canNavigateToNext { showNeighbor(1) }
        }
        .onAppear {
            photoLibraryManager.requireIdentifierSnapshotsForChanges()
            cellFrame = currentCellFrame()
            loadAssetAtCurrentIndex()
            // The photo has to be laid out over its cell once before it can grow.
            DispatchQueue.main.async {
                withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { isExpanded = true }
            }
        }
        .onDisappear {
            cleanupCurrentAsset()
        }
        .onChange(of: isInfoPanelVisible) { _, visible in
            if visible, let currentItem {
                isInfoPanelMounted = true
                loadPanelDetails(for: currentItem)
            }
        }
        .onChange(of: displayedPhase == .loaded) { _, _ in
            downloadCloudNeighbors()
        }
        .onChange(of: isZoomed) { _, _ in
            loadZoomResolutionIfNeeded()
        }
        .onChange(of: currentIndex) { _, _ in
            // An index correction after a PhotoKit refresh is not navigation to
            // another photo: preserve zoom, info panel, and video playback.
            if let currentItem, item(at: currentIndex)?.id == currentItem.id { return }
            cleanupCurrentAsset()
            resetAssetStates()
            loadAssetAtCurrentIndex()
        }
        .onReceive(photoLibraryManager.$timeline.dropFirst().receive(on: RunLoop.main)) { _ in
            followTimeline()
        }
        .onReceive(photoLibraryManager.$orderedIdentifiersGeneration.receive(on: RunLoop.main)) { generation in
            guard let generation,
                  generation == photoLibraryManager.assetFetchGeneration,
                  photoLibraryManager.orderedIdentifiersGeneration == generation,
                  let previousAsset = currentAsset else { return }

            let updatedIndex: Int
            let actualIndex: Int
            if let indices = displayIndices {
                // Filtered positions remain valid across content-only fetch
                // replacements. Resolve the current photo directly at its
                // original position, without scanning the entire identifier list.
                guard displayIndexGeneration == photoLibraryManager.assetIndexGeneration,
                      case .local(let localIndex) = timeline[currentIndex],
                      indices.indices.contains(localIndex) else { return }
                updatedIndex = currentIndex
                actualIndex = indices[localIndex]
            } else {
                // Structural edits can shift unfiltered positions. Reconcile by
                // identity before loading any image from the replacement fetch.
                guard let index = photoLibraryManager.orderedLocalIdentifiers.firstIndex(
                    of: previousAsset.localIdentifier
                ), let position = timeline.position(of: .local(index)) else {
                    isPresented = false
                    return
                }
                updatedIndex = position
                actualIndex = index
            }

            // Do not silently show a different photo at a reused filter index.
            guard let updatedAsset = photoLibraryManager.asset(at: actualIndex),
                  updatedAsset.localIdentifier == previousAsset.localIdentifier else {
                isPresented = false
                return
            }

            // A nonincremental PhotoKit change supplies no per-asset edit
            // identifiers. Refresh the open asset just as the grid does when
            // the current fetch generation requires a full content reload.
            let updatedContentRevision = ThumbnailCache.shared.contentRevision(
                for: updatedAsset.localIdentifier
            )
            let wasEdited = PhotoAssetContentRevision.needsReload(
                previousIdentifier: previousAsset.localIdentifier,
                previousRevision: currentContentRevision,
                currentIdentifier: updatedAsset.localIdentifier,
                currentRevision: updatedContentRevision
            ) || photoLibraryManager.fullReloadGeneration == generation
                || updatedAsset.modificationDate != previousAsset.modificationDate
            if updatedIndex != currentIndex {
                currentIndex = updatedIndex
                loadNeighborPreviews()
            }
            if wasEdited {
                // Fetch result change details report content/metadata edits even
                // when an asset remains at the exact same index.
                reloadEdited(.local(updatedAsset), revision: updatedContentRevision)
            } else {
                currentItem = .local(updatedAsset)
                currentContentRevision = updatedContentRevision
            }
        }
    }

    /// Photos on the server or this device appeared or disappeared around the open one.
    private func followTimeline() {
        guard displayTimeline == nil, let currentItem else { return }
        let position: Int?
        switch currentItem {
        case .server(let asset):
            if let (copy, index) = savedCopy(of: asset) {
                // The same picture, so what is on screen or playing stays.
                self.currentItem = .local(copy)
                currentContentRevision = ThumbnailCache.shared.contentRevision(for: copy.localIdentifier)
                position = timeline.position(of: .local(index))
                if preview.phase == .failed { loadImage(for: .local(copy)) }
            } else {
                position = timeline.position(of: .server(asset))
            }
        case .local(let asset):
            // A photo that left the library is handled with the identifier snapshot.
            guard let index = photoLibraryManager.fetchResult?.index(of: asset), index != NSNotFound else { return }
            position = timeline.position(of: .local(index))
        }
        guard let position else {
            isPresented = false
            return
        }
        currentIndex = position
        if case .server(let shown) = currentItem, case .server(let latest) = timeline[position],
           latest.imageVersion != shown.imageVersion {
            reloadEdited(.server(latest))
        } else {
            loadNeighborPreviews()
        }
    }

    /// The local photo a server photo was saved as, once the library lists it.
    private func savedCopy(of asset: RemoteAsset) -> (PHAsset, Int)? {
        guard let identifier = savedCopies[asset.id],
              let copy = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
              let index = photoLibraryManager.fetchResult?.index(of: copy), index != NSNotFound else { return nil }
        return (copy, index)
    }

    /// The previous image stays up until the edited one is ready.
    private func reloadEdited(_ item: LibraryItem, revision: PhotoAssetContentRevision? = nil) {
        let previousImage = preview.image
        cleanupCurrentAsset()
        resetAssetStates()
        currentItem = item
        currentContentRevision = revision
        loadCurrentAsset(placeholder: previousImage)
    }
    
    private func loadAssetAtCurrentIndex(slidIn: NeighborPreview? = nil) {
        isZoomed = false
        currentItem = item(at: currentIndex)
        if let currentItem {
            if case .local(let asset) = currentItem {
                currentContentRevision = ThumbnailCache.shared.contentRevision(for: asset.localIdentifier)
            }
            loadCurrentAsset(placeholder: slidIn?.itemId == currentItem.id ? slidIn?.image : nil)
        }
    }
    
    // MARK: - Drag Handling
    
    private func handleUIKitDragChanged(translation: CGPoint, panelHeight: CGFloat) {
        guard !isPaging else { return }
        let dx = translation.x
        let dy = translation.y
        
        if currentDragMode == .none {
            let isHorizontal = abs(dx) > abs(dy)
            if isZoomed {
                // A zoomed photo only hands over drags that turn the page.
                currentDragMode = .horizontal
            } else if infoPanelProgress > 0.5 && dy > 5 {
                currentDragMode = .closePanel
            } else if isHorizontal && abs(dx) > 5 {
                currentDragMode = .horizontal
            } else if dy < -5 && infoPanelProgress < 0.9 {
                currentDragMode = .openPanel
            } else if dy > 5 && infoPanelProgress < 0.1 {
                currentDragMode = .dismiss
                cellLocator.reveal(item: currentIndex)
            }
        }
        
        // Track the finger 1:1; a fixed short range moved the panel faster than the drag.
        switch currentDragMode {
        case .horizontal:
            // Resist at the first and last photo instead of revealing nothing.
            let hasNeighbor = dx > 0 ? canNavigateToPrevious : canNavigateToNext
            pagePosition.x = hasNeighbor ? dx : dx * 0.3
        case .openPanel:
            infoPanelProgress = max(0, min(1, -dy / panelHeight))
        case .closePanel:
            infoPanelProgress = max(0, min(1, 1.0 - dy / panelHeight))
        case .dismiss:
            offset = CGSize(width: dx, height: dy)
            dragProgress = min(1, max(0, dy / dismissThreshold))
        case .none:
            break
        }
    }
    
    private func handleUIKitDragEnded(translation: CGPoint, velocity: CGPoint, pageWidth: CGFloat) {
        guard !isPaging else { return }
        let horizontalTranslation = translation.x
        let horizontalVelocity = velocity.x
        let verticalVelocity = velocity.y
        
        let mode = currentDragMode
        currentDragMode = .none
        
        switch mode {
        case .horizontal:
            let shouldNavigate = abs(horizontalTranslation) > horizontalSwipeThreshold || abs(horizontalVelocity) > 300
            if shouldNavigate {
                let showsPrevious = horizontalTranslation > 0 || horizontalVelocity > 300
                navigate(by: showsPrevious ? -1 : 1, pageWidth: pageWidth)
            } else {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    pagePosition.x = 0
                }
            }
            
        case .openPanel:
            let shouldOpen = infoPanelProgress > 0.3 || verticalVelocity < -300
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                infoPanelProgress = shouldOpen ? 1 : 0
            }
            
        case .closePanel:
            let shouldClose = infoPanelProgress < 0.7 || verticalVelocity > 300
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                infoPanelProgress = shouldClose ? 0 : 1
            }
            
        case .dismiss:
            let shouldDismiss = dragProgress > 0.5 || verticalVelocity > 500
            if shouldDismiss {
                dismissViewer()
            } else {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    offset = .zero
                    dragProgress = 0
                }
            }
            
        case .none:
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                if infoPanelProgress > 0 && infoPanelProgress < 1 {
                    infoPanelProgress = infoPanelProgress > 0.5 ? 1 : 0
                }
                if offset != .zero {
                    offset = .zero
                    dragProgress = 0
                }
                if pagePosition.x != 0 {
                    pagePosition.x = 0
                }
            }
        }
    }
    
    // MARK: - Navigation
    
    private var canNavigateToPrevious: Bool {
        isNavigationIndexReady && currentIndex > 0
    }

    private var canNavigateToNext: Bool {
        isNavigationIndexReady && currentIndex < totalCount - 1
    }
    
    private func navigate(by step: Int, pageWidth: CGFloat) {
        guard step < 0 ? canNavigateToPrevious : canNavigateToNext else {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { pagePosition.x = 0 }
            return
        }
        isPaging = true
        withAnimation(.easeOut(duration: 0.22)) {
            pagePosition.x = -CGFloat(step) * (pageWidth + Self.pageSpacing)
        } completion: {
            isPaging = false
            showNeighbor(step)
        }
    }

    /// Swaps to the adjacent asset in one update, starting from the preview that
    /// just slid in so the page never flashes black.
    private func showNeighbor(_ step: Int) {
        pagePosition.x = 0
        // The library can change while the page is still sliding.
        guard step < 0 ? canNavigateToPrevious : canNavigateToNext else { return }
        let slidIn = neighborPreviews[step]
        cleanupCurrentAsset()
        resetAssetStates()
        currentIndex += step
        loadAssetAtCurrentIndex(slidIn: slidIn)
    }

    private func loadNeighborPreviews() {
        cancelNeighborRequests()
        neighborPreviews = [:]
        guard isNavigationIndexReady else { return }
        let contentGeneration = assetContentGeneration
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        // iCloud originals are left to downloadCloudNeighbors.
        options.isNetworkAccessAllowed = false
        // Half the screen's pixels is enough for a moving image and a quarter of the memory.
        let side = Self.screenImageDimension / 2

        for step in [-1, 1] {
            let index = currentIndex + step
            guard index >= 0, index < totalCount, let item = item(at: index) else { continue }
            let asset: PHAsset
            switch item {
            case .local(let localAsset):
                asset = localAsset
            case .server(let serverAsset):
                if let thumbnail = RemoteImageLoader.shared.cachedThumbnail(for: serverAsset) {
                    neighborPreviews[step] = NeighborPreview(itemId: item.id, image: thumbnail)
                } else {
                    loadServerNeighbor(serverAsset, step: step, size: .thumbnail)
                }
                cloudNeighbors[step] = item
                continue
            }
            let requestID = PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: side, height: side),
                contentMode: .aspectFit,
                options: options
            ) { image, info in
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                let isInCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                Task { @MainActor in
                    guard self.assetContentGeneration == contentGeneration else { return }
                    if let image {
                        self.neighborPreviews[step] = NeighborPreview(itemId: item.id, image: image)
                    }
                    if !isDegraded, isInCloud, asset.mediaType == .image {
                        self.cloudNeighbors[step] = item
                        self.downloadCloudNeighbors()
                    }
                }
            }
            neighborRequestIDs.append(requestID)
        }
        downloadCloudNeighbors()
    }

    private func loadServerNeighbor(_ asset: RemoteAsset, step: Int, size: RemoteImageLoader.Size) {
        let contentGeneration = assetContentGeneration
        neighborTasks.append(Task {
            guard let image = try? await RemoteImageLoader.shared.image(
                for: asset, size: size, connection: settingsManager.remoteConnection
            ), assetContentGeneration == contentGeneration else { return }
            // The larger preview can arrive before the thumbnail.
            guard size != .thumbnail || neighborPreviews[step] == nil else { return }
            neighborPreviews[step] = NeighborPreview(itemId: asset.serverId, image: image)
        })
    }

    /// Fetches adjacent iCloud and server photos so the next swipe lands on a sharp image. Waits
    /// for the photo on screen, which must not share its bandwidth.
    private func downloadCloudNeighbors() {
        guard displayedPhase == .loaded, !cloudNeighbors.isEmpty,
              NetworkReachability.shared.allowsSpeculativeDownloads else { return }
        let contentGeneration = assetContentGeneration
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = true

        for (step, item) in cloudNeighbors {
            let asset: PHAsset
            switch item {
            case .local(let localAsset):
                asset = localAsset
            case .server(let serverAsset):
                loadServerNeighbor(serverAsset, step: step, size: .preview)
                continue
            }
            let requestID = PHImageManager.default().requestImage(
                for: asset,
                targetSize: Self.targetSize(for: asset, maxDimension: Self.screenImageDimension),
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                guard let image else { return }
                Task { @MainActor in
                    guard self.assetContentGeneration == contentGeneration else { return }
                    self.neighborPreviews[step] = NeighborPreview(itemId: item.id, image: image)
                }
            }
            neighborRequestIDs.append(requestID)
        }
        cloudNeighbors = [:]
    }

    private static func targetSize(for asset: PHAsset, maxDimension: CGFloat) -> CGSize {
        CGSize(
            width: max(1, min(CGFloat(asset.pixelWidth), maxDimension)),
            height: max(1, min(CGFloat(asset.pixelHeight), maxDimension))
        )
    }

    private func cancelNeighborRequests() {
        neighborRequestIDs.forEach(PHImageManager.default().cancelImageRequest)
        neighborRequestIDs = []
        neighborTasks.forEach { $0.cancel() }
        neighborTasks = []
        cloudNeighbors = [:]
    }

    private func dismissViewer() {
        cellLocator.reveal(item: currentIndex)
        cellFrame = currentCellFrame()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
            isExpanded = false
            offset = .zero
            infoPanelProgress = 0
            isPresented = false
        }
    }

    private func currentCellFrame() -> CGRect? {
        UIAccessibility.isReduceMotionEnabled ? nil : cellLocator.frame(ofItem: currentIndex)
    }

    /// Until expanded, covers the photo's grid cell with the same square crop the
    /// cell shows, so opening and closing move one continuous picture.
    private func zoomedToCell(_ content: some View, item: LibraryItem, page: CGRect) -> some View {
        let cell = isExpanded ? nil : cellFrame
        let photo = AVMakeRect(aspectRatio: pixelSize(of: item), insideRect: page)
        let side = max(1, min(photo.width, photo.height))
        return content
            .frame(width: page.width, height: page.height)
            .frame(width: cell == nil ? page.width : side, height: cell == nil ? page.height : side)
            .clipped()
            .scaleEffect(cell.map { $0.width / side } ?? 1)
            .offset(x: cell.map { $0.midX - page.midX } ?? 0, y: cell.map { $0.midY - page.midY } ?? 0)
    }
    
    // MARK: - Content Views
    
    @ViewBuilder
    private func photoContent(geometry: GeometryProxy) -> some View {
        if let currentItem {
            Group {
                if currentItem.isVideo {
                    videoContent(item: currentItem, geometry: geometry)
                } else {
                    imageContent(item: currentItem, geometry: geometry)
                }
            }
            .modifier(PageOffset(position: pagePosition))
        }
    }
    
    /// Mounted before any image arrives, so swiping and closing always work.
    private func imageContent(item: LibraryItem, geometry: GeometryProxy) -> some View {
        ZoomableImageView(
            image: preview.image,
            photoIdentifier: item.id,
            photoSize: pixelSize(of: item),
            isLive: item.localAsset?.playbackStyle == .livePhoto,
            livePhoto: livePhoto,
            isLivePlaying: $isLivePlaying,
            isZoomed: $isZoomed,
            onSingleTap: {
                if isInfoPanelVisible {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                        infoPanelProgress = 0
                    }
                } else {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isPhotoChromeHidden.toggle()
                    }
                }
            },
            onLivePress: { isPressed in
                if isPressed {
                    playLivePhoto()
                } else {
                    // A download keeps going, so the next press plays at once.
                    isLivePlaying = false
                }
            },
            onDragChanged: { translation in
                handleUIKitDragChanged(translation: translation, panelHeight: infoPanelHeight(for: geometry))
            },
            onDragEnded: { translation, velocity in
                handleUIKitDragEnded(translation: translation, velocity: velocity, pageWidth: geometry.size.width)
            }
        )
        .accessibilityElement()
        .accessibilityLabel(item.creationDate.map(formatDateTime) ?? L10n.PhotoGrid.itemPhoto)
        .accessibilityAddTraits(.isImage)
    }

    /// The server cannot measure every file; its picture then tells the shape.
    private func pixelSize(of item: LibraryItem) -> CGSize {
        guard item.pixelWidth > 0, item.pixelHeight > 0 else {
            return preview.image?.size ?? CGSize(width: 1, height: 1)
        }
        return CGSize(width: item.pixelWidth, height: item.pixelHeight)
    }
    
    private func videoContent(item: LibraryItem, geometry: GeometryProxy) -> some View {
        let size = pixelSize(of: item)
        let aspectRatio = size.width / size.height
        
        return ZStack {
            // The poster stays below the player, whose layer is clear until its first frame.
            if let image = preview.image {
                Color.clear
                    .aspectRatio(aspectRatio, contentMode: .fit)
                    .overlay { Image(uiImage: image).resizable().scaledToFit() }
            }
            
            // Fills the page, so gestures also work beside the video and while it loads.
            NativeVideoPlayerView(
                player: player,
                onTap: {
                    handleVideoTap()
                },
                onDragChanged: { translation in
                    handleUIKitDragChanged(translation: translation, panelHeight: infoPanelHeight(for: geometry))
                },
                onDragEnded: { translation, velocity in
                    handleUIKitDragEnded(translation: translation, velocity: velocity, pageWidth: geometry.size.width)
                }
            )
            
            if let player {
                VideoControlsOverlay(
                    player: player,
                    duration: item.duration,
                    isPlaying: $isVideoPlaying,
                    isVisible: $showVideoControls
                )
                .aspectRatio(aspectRatio, contentMode: .fit)
            }
        }
    }

    // MARK: - Load Status

    private var displayedPhase: MediaLoadPhase {
        guard currentItem?.isVideo == true else {
            return preview.phase == .loaded ? livePhotoPhase : preview.phase
        }
        return videoPhase == .loaded && isVideoBuffering ? .loading(progress: nil) : videoPhase
    }

    /// Bottom-trailing over a picture, centered while there is nothing to look at.
    private var loadBadge: some View {
        MediaLoadBadge(phase: displayedPhase, retry: retryLoading)
            // Each photo restarts the reveal delay.
            .id(assetContentGeneration)
            .padding(16)
            // Clear of the playback position and time labels.
            .padding(.bottom, player == nil ? 0 : 64)
            .frame(
                maxWidth: .infinity, maxHeight: .infinity,
                alignment: preview.image == nil ? .center : .bottomTrailing
            )
            .modifier(PageOffset(position: pagePosition))
            .opacity((1 - dragProgress) * (1 - infoPanelProgress))
    }

    private func retryLoading() {
        guard let currentItem else { return }
        if currentItem.isVideo {
            loadVideo(for: currentItem)
        } else if preview.phase == .loaded {
            playLivePhoto()
        } else {
            loadImage(for: currentItem)
        }
    }
    
    private func handleVideoTap() {
        if isInfoPanelVisible {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                infoPanelProgress = 0
            }
        } else {
            withAnimation(.easeInOut(duration: 0.2)) {
                showVideoControls.toggle()
            }
        }
    }
    
    private var topBar: some View {
        VStack {
            // Leading edge: a portrait video has its own controls on the trailing edge.
            HStack(spacing: 10) {
                TopBarButton(title: L10n.PhotoDetail.close, symbol: "xmark", action: dismissViewer)
                TopBarButton(title: L10n.PhotoDetail.info, symbol: "info") {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                        infoPanelProgress = isInfoPanelVisible ? 0 : 1
                    }
                }
                if let currentItem {
                    TransferButton(item: currentItem) { asset, identifier in
                        savedCopies[asset.id] = identifier
                        followTimeline()
                    }
                }
                Spacer()
                if currentAsset?.playbackStyle == .livePhoto {
                    TopBarButton(title: L10n.PhotoDetail.playLivePhoto, symbol: "livephoto", action: playLivePhoto)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            Spacer()
        }
        .environment(\.colorScheme, .dark)
        .opacity(isChromeVisible ? 1 - dragProgress : 0)
        .allowsHitTesting(isChromeVisible)
    }

    // MARK: - Info Panel
    
    private var cardBackground: Color {
        Color(UIColor.secondarySystemGroupedBackground)
    }
    
    @ViewBuilder
    private func infoPanelView(geometry: GeometryProxy) -> some View {
        let panelHeight = infoPanelHeight(for: geometry)
        
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                if isInfoPanelMounted {
                    mainInfoCard
                        .transition(.identity)
                }
                
                // MapKit allocates a Metal renderer and tile caches per instance; build
                // it only while the panel is on screen, not for every swiped photo.
                if let loc = location, isInfoPanelVisible {
                    LocationMapView(coordinate: loc.coordinate, locationName: locationName, thumbnail: preview.image)
                        .background(cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        // Map(initialPosition:) ignores later coordinate changes.
                        .id(currentItem?.id)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 32)
            // The panel itself follows the finger; cancel the scroll view's rubber band
            // so the content does not move twice as far.
            .offset(y: isDraggingInfoPanel ? -infoPanelOverscroll : 0)
            // Measured outside the offset to avoid feedback. Bool and clamped values change
            // only at the top edge, so normal scrolling does not re-render every frame.
            .onGeometryChange(for: Bool.self) {
                $0.frame(in: .named(Self.infoPanelScrollSpace)).minY >= -1
            } action: { isInfoPanelScrollAtTop = $0 }
            .onGeometryChange(for: CGFloat.self) {
                max(0, $0.frame(in: .named(Self.infoPanelScrollSpace)).minY)
            } action: { infoPanelOverscroll = $0 }
        }
        .coordinateSpace(name: Self.infoPanelScrollSpace)
        .simultaneousGesture(
            DragGesture(minimumDistance: 10, coordinateSpace: .global)
                .onChanged { value in
                    let dy = value.translation.height
                    if !isDraggingInfoPanel {
                        guard isInfoPanelScrollAtTop, dy > abs(value.translation.width) else { return }
                        isDraggingInfoPanel = true
                        // Distance already spent scrolling the content back to the top
                        // must not move the panel.
                        infoPanelDragBaseline = dy
                    }
                    infoPanelProgress = max(0, min(1, 1 - (dy - infoPanelDragBaseline) / panelHeight))
                }
                .onEnded { value in
                    guard isDraggingInfoPanel else { return }
                    isDraggingInfoPanel = false
                    let shouldClose = infoPanelProgress < 0.7 || value.velocity.height > 300
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                        infoPanelProgress = shouldClose ? 0 : 1
                    }
                }
        )
        .frame(maxWidth: .infinity)
        .frame(height: panelHeight)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.systemGroupedBackground))
                .shadow(color: .black.opacity(0.3), radius: 20, y: -5)
        )
        .offset(y: geometry.size.height - panelHeight + infoPanelCurrentOffset(for: geometry))
        .accessibilityHidden(!isInfoPanelVisible)
    }
    
    private var mainInfoCard: some View {
        let badge = PhotoInfoFormat.formatBadge(fileName: fileName)
        let isScreenshot = currentAsset?.mediaSubtypes.contains(.photoScreenshot) ?? false
        let cameraText = cameraInfo ?? (isScreenshot ? L10n.PhotoDetail.screenshot : nil)
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                if let date = currentItem?.creationDate {
                    Text(formatDateTime(date))
                        .font(.body.weight(.medium))
                        .foregroundColor(.primary)
                }
                Text(fileName.map { ($0 as NSString).deletingPathExtension }
                    ?? (didServerDetailsFail ? L10n.PhotoDetail.loadFailed : L10n.PhotoDetail.fileNameUnknown))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .redacted(reason: isFileInfoLoaded ? [] : .placeholder)
                if let status = currentAsset.flatMap({ HashManager.shared.syncStatusCache[$0.localIdentifier] }) {
                    Label(status.localizedTitle, systemImage: status.symbolName)
                        .font(.subheadline)
                        .foregroundStyle(status == .uploaded ? Color.green : Color.secondary)
                        .padding(.top, 2)
                } else if case .server = currentItem {
                    Label(L10n.SyncStatus.serverOnly, systemImage: RemoteAsset.symbolName)
                        .font(.subheadline)
                        .foregroundStyle(.blue)
                        .padding(.top, 2)
                }
            }
            .infoCardRow()
            
            if cameraText != nil || badge != nil {
                Divider()
                HStack {
                    Text(cameraText ?? "")
                        .font(.body)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Spacer()
                    if let badge {
                        Text(badge)
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color(UIColor.tertiarySystemFill), in: Capsule())
                    }
                    if isScreenshot {
                        Image(systemName: "camera.viewfinder")
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                            .frame(width: 30, height: 30)
                            .background(Color(UIColor.tertiarySystemFill), in: Circle())
                    }
                }
                .infoCardRow()
            }
            
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text(lensSummary ?? L10n.PhotoDetail.noLensInfo)
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .redacted(reason: isExifLoaded ? [] : .placeholder)
                Text(fileMetadataString)
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .infoCardRow()
            
            Divider()
            HStack(spacing: 0) {
                let items = exifItems.isEmpty ? Array(repeating: "-", count: 5) : exifItems
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    if index > 0 {
                        Divider().frame(height: 18)
                    }
                    Text(item)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 12)
            .redacted(reason: isExifLoaded ? [] : .placeholder)
        }
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
    
    private var fileMetadataString: String {
        guard let item = currentItem else { return "" }
        var parts: [String] = []
        if let mp = PhotoInfoFormat.megapixels(width: item.pixelWidth, height: item.pixelHeight) {
            parts.append(mp)
        }
        if item.pixelWidth > 0 {
            parts.append("\(item.pixelWidth) × \(item.pixelHeight)")
        }
        if let size = fileSize {
            parts.append(formatFileSize(size))
        }
        if item.isVideo {
            parts.append(formatDuration(item.duration))
        }
        return parts.joined(separator: " • ")
    }
    
    private func formatDateTime(_ date: Date) -> String {
        date.formatted(
            .dateTime.year().month(.wide).day().weekday(.wide).hour().minute()
                .locale(LanguageManager.shared.locale)
        )
    }
    
    private func formatFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
    
    // MARK: - Asset Lifecycle
    
    private func loadCurrentAsset(placeholder: UIImage? = nil) {
        guard let item = currentItem else { return }
        let cachedThumbnail: UIImage? = switch item {
        case .local(let asset):
            ThumbnailCache.shared.cachedThumbnail(for: asset.localIdentifier, targetSize: thumbnailTargetSize)
        case .server(let asset):
            RemoteImageLoader.shared.cachedThumbnail(for: asset)
        }
        preview = PhotoPreviewState(placeholder: placeholder ?? cachedThumbnail, photoSize: pixelSize(of: item))
        didRequestZoomResolution = false
        loadImage(for: item)
        if item.isVideo {
            loadVideo(for: item)
        }
        loadNeighborPreviews()
        // The panel stays open across navigation, so the new asset needs its
        // place and EXIF details right away.
        if isInfoPanelVisible {
            loadPanelDetails(for: item)
        }
    }
    
    private func cleanupCurrentAsset() {
        imageLoadGeneration &+= 1
        assetContentGeneration &+= 1
        // Navigation must not leave original reads or iCloud downloads running for
        // photos that are no longer shown.
        panelMetadataTask?.cancel()
        panelMetadataTask = nil
        cancelNeighborRequests()
        if let requestID = imageRequestID {
            PHImageManager.default().cancelImageRequest(requestID)
            imageRequestID = nil
        }
        serverImageTask?.cancel()
        serverImageTask = nil
        if let requestID = videoRequestID {
            PHImageManager.default().cancelImageRequest(requestID)
            videoRequestID = nil
        }
        if let requestID = livePhotoRequestID {
            PHImageManager.default().cancelImageRequest(requestID)
            livePhotoRequestID = nil
        }
        stopPlayer()
    }

    private func stopPlayer() {
        playerStatusObservation = nil
        playerItemObservation = nil
        player?.pause()
        player = nil
        if let observer = playerEndObserver {
            NotificationCenter.default.removeObserver(observer)
            playerEndObserver = nil
        }
    }
    
    private func resetAssetStates() {
        currentItem = nil
        currentContentRevision = nil
        preview = PhotoPreviewState()
        offset = .zero
        dragProgress = 0
        currentDragMode = .none
        livePhoto = nil
        livePhotoPhase = .loaded
        isLivePlaying = false
        videoPhase = .loaded
        isVideoBuffering = false
        isVideoPlaying = false
        showVideoControls = true
        location = nil
        locationName = nil
        cameraInfo = nil
        lensSummary = nil
        exifItems = []
        isExifLoaded = false
        fileName = nil
        fileSize = nil
        isFileInfoLoaded = false
        didServerDetailsFail = false
    }
    
    // MARK: - Data Loading
    
    /// Zooming in needs more pixels than the screen-sized image. It waits for that
    /// image first, so an iCloud download in progress is not restarted.
    private func loadZoomResolutionIfNeeded() {
        guard isZoomed, !didRequestZoomResolution, preview.phase == .loaded,
              let item = currentItem, !item.isVideo else { return }
        switch item {
        case .local(let asset):
            guard max(asset.pixelWidth, asset.pixelHeight) > Int(Self.screenImageDimension) else { return }
            didRequestZoomResolution = true
            loadLocalImage(for: asset, maxDimension: Self.maxDisplayImageDimension)
        case .server(let asset):
            didRequestZoomResolution = true
            loadServerImage(for: asset, size: .fullsize)
        }
    }

    private func loadImage(for item: LibraryItem) {
        switch item {
        case .local(let asset): loadLocalImage(for: asset, maxDimension: Self.screenImageDimension)
        case .server(let asset): loadServerImage(for: asset, size: .preview)
        }
    }

    private func loadServerImage(for asset: RemoteAsset, size: RemoteImageLoader.Size) {
        imageLoadGeneration &+= 1
        let requestGeneration = imageLoadGeneration
        serverImageTask?.cancel()
        preview.startLoading()
        serverImageTask = Task {
            do {
                let image = try await RemoteImageLoader.shared.image(
                    for: asset, size: size, connection: settingsManager.remoteConnection
                )
                guard isPresented, imageLoadGeneration == requestGeneration else { return }
                preview.finish(with: image)
                loadZoomResolutionIfNeeded()
            } catch {
                guard isPresented, imageLoadGeneration == requestGeneration else { return }
                logWarning("Server photo failed to load (\(size.rawValue)): \(error.localizedDescription)", category: .api)
                preview.finish(with: nil)
                // Zooming in again retries a failed zoom upgrade.
                didRequestZoomResolution = false
            }
        }
    }

    private func loadLocalImage(for asset: PHAsset, maxDimension: CGFloat) {
        imageLoadGeneration &+= 1
        let requestGeneration = imageLoadGeneration
        if let requestID = imageRequestID {
            PHImageManager.default().cancelImageRequest(requestID)
        }
        preview.startLoading()
        let isVideo = asset.mediaType == .video
        let options = PHImageRequestOptions()
        // Delivers the low-quality version stored on the device first, so an iCloud
        // photo is visible while its original downloads.
        options.deliveryMode = .opportunistic
        // A video's poster is covered by the player, which downloads the video itself.
        options.isNetworkAccessAllowed = !isVideo
        options.resizeMode = .exact
        options.progressHandler = { progress, _, _, _ in
            Task { @MainActor in
                guard self.imageLoadGeneration == requestGeneration else { return }
                self.preview.updateProgress(progress)
            }
        }

        // A bounded PhotoKit image is sufficient for a sharp screen/zoom preview.
        // The original file remains untouched for uploads and metadata extraction.
        let targetSize = Self.targetSize(for: asset, maxDimension: maxDimension)

        imageRequestID = PHImageManager.default().requestImage(
            for: asset,
            targetSize: targetSize,
            contentMode: .aspectFit,
            options: options
        ) { image, info in
            let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            let errorDescription = (info?[PHImageErrorKey] as? Error)?.localizedDescription ?? "no image returned"

            Task { @MainActor in
                // Our own cancellations advance the generation first, so a missing
                // image that passes this check is a failure.
                guard self.isPresented, self.imageLoadGeneration == requestGeneration else { return }
                if isDegraded {
                    if let image { self.preview.receivePreview(image) }
                    return
                }
                self.preview.finish(with: image)
                if image != nil {
                    self.loadZoomResolutionIfNeeded()
                } else {
                    // Zooming in again retries a failed zoom upgrade.
                    self.didRequestZoomResolution = false
                    if !isVideo {
                        logWarning("Unable to load photo preview: \(errorDescription)", category: .app)
                    }
                }
            }
        }
    }
    
    private func playLivePhoto() {
        guard let asset = currentAsset else { return }
        isLivePlaying = true
        guard livePhoto == nil else { return }
        if case .loading = livePhotoPhase { return }
        livePhotoPhase = .loading(progress: nil)
        let contentGeneration = assetContentGeneration
        
        let options = PHLivePhotoRequestOptions()
        options.isNetworkAccessAllowed = true
        // A single result that always includes the video part.
        options.deliveryMode = .highQualityFormat
        options.progressHandler = { progress, _, _, _ in
            Task { @MainActor in
                guard self.assetContentGeneration == contentGeneration,
                      case .loading = self.livePhotoPhase else { return }
                self.livePhotoPhase = .loading(progress: progress)
            }
        }
        
        let side = Self.screenImageDimension
        livePhotoRequestID = PHImageManager.default().requestLivePhoto(
            for: asset,
            targetSize: CGSize(width: side, height: side),
            contentMode: .aspectFit,
            options: options
        ) { result, info in
            let errorDescription = (info?[PHImageErrorKey] as? Error)?.localizedDescription ?? "no Live Photo returned"
            Task { @MainActor in
                guard self.assetContentGeneration == contentGeneration else { return }
                self.livePhoto = result
                self.livePhotoPhase = result == nil ? .failed : .loaded
                if result == nil {
                    self.isLivePlaying = false
                    logWarning("Unable to load Live Photo: \(errorDescription)", category: .app)
                }
            }
        }
    }
    
    private func loadVideo(for item: LibraryItem) {
        videoPhase = .loading(progress: nil)
        switch item {
        case .local(let asset): loadLocalVideo(for: asset)
        case .server(let asset): loadServerVideo(for: asset)
        }
    }

    private func loadServerVideo(for asset: RemoteAsset) {
        guard let video = RemoteImageLoader.shared.videoAsset(
            for: asset, connection: settingsManager.remoteConnection
        ) else {
            videoPhase = .failed
            return
        }
        let playerItem = AVPlayerItem(asset: video)
        playerItemObservation = playerItem.observe(\.status) { observed, _ in
            guard observed.status == .failed else { return }
            let errorDescription = observed.error?.localizedDescription ?? "unknown"
            Task { @MainActor in
                guard observed === self.player?.currentItem else { return }
                logWarning("Unable to play server video: \(errorDescription)", category: .api)
                self.stopPlayer()
                self.videoPhase = .failed
            }
        }
        videoPhase = .loaded
        play(playerItem)
    }

    private func play(_ playerItem: AVPlayerItem) {
        let avPlayer = AVPlayer(playerItem: playerItem)
        player = avPlayer
        playerStatusObservation = avPlayer.observe(\.timeControlStatus) { observed, _ in
            Task { @MainActor in
                guard observed === self.player else { return }
                self.isVideoBuffering = observed.timeControlStatus == .waitingToPlayAtSpecifiedRate
            }
        }
        avPlayer.play()
        isVideoPlaying = true
        
        playerEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak avPlayer] _ in
            avPlayer?.seek(to: .zero)
            self.isVideoPlaying = false
        }
    }

    private func loadLocalVideo(for asset: PHAsset) {
        let contentGeneration = assetContentGeneration
        
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        options.progressHandler = { progress, _, _, _ in
            Task { @MainActor in
                guard self.assetContentGeneration == contentGeneration,
                      case .loading = self.videoPhase else { return }
                self.videoPhase = .loading(progress: progress)
            }
        }
        
        videoRequestID = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { playerItem, info in
            let errorDescription = (info?[PHImageErrorKey] as? Error)?.localizedDescription ?? "no video returned"
            Task { @MainActor in
                guard self.assetContentGeneration == contentGeneration,
                      asset.localIdentifier == self.currentAsset?.localIdentifier else { return }
                self.videoPhase = playerItem == nil ? .failed : .loaded
                
                if let playerItem = playerItem {
                    self.play(playerItem)
                } else {
                    logWarning("Unable to load video: \(errorDescription)", category: .app)
                }
            }
        }
    }
    
    private func loadFileInfo(for asset: PHAsset) {
        let contentGeneration = assetContentGeneration
        Task.detached(priority: .userInitiated) {
            let primaryResource = PHAssetResource.assetResources(for: asset).first
            let resourceFilename = primaryResource?.resolvedFilename(using: asset)
            // KVC fileSize avoids materializing the original just to show a
            // size badge; requestData streaming here retained the whole file.
            let fileSizeValue = (primaryResource?.value(forKey: "fileSize") as? CLong).map(Int64.init)
            await MainActor.run {
                guard self.assetContentGeneration == contentGeneration else { return }
                self.fileName = resourceFilename
                self.fileSize = fileSizeValue
                self.isFileInfoLoaded = true
            }
        }
    }

    /// Everything only the info panel shows. Loaded when it is opened, not for every
    /// swiped photo: the place name needs a network call and EXIF reads the original.
    private func loadPanelDetails(for item: LibraryItem) {
        guard panelDetailsGeneration != assetContentGeneration else { return }
        panelDetailsGeneration = assetContentGeneration
        switch item {
        case .local(let asset):
            showLocation(asset.location)
            loadFileInfo(for: asset)
            loadCameraDetails(for: asset)
        case .server(let asset):
            loadServerDetails(for: asset)
        }
    }

    private func loadServerDetails(for asset: RemoteAsset) {
        let contentGeneration = assetContentGeneration
        let connection = settingsManager.remoteConnection
        didServerDetailsFail = false
        panelMetadataTask?.cancel()
        panelMetadataTask = Task {
            do {
                let details = try await ImmichAPIService.shared.fetchAssetDetails(
                    assetId: asset.serverId, serverURL: connection.serverURL, apiKey: connection.accessToken
                )
                guard assetContentGeneration == contentGeneration else { return }
                let exif = details.exifInfo
                let focal = exif?.focalLength.map { "\(PhotoInfoFormat.trimmed($0)) mm" }
                let aperture = exif?.fNumber.map(PhotoInfoFormat.aperture)
                fileName = details.originalFileName
                fileSize = exif?.fileSizeInByte
                cameraInfo = PhotoInfoFormat.cameraName(make: exif?.make, model: exif?.model)
                lensSummary = PhotoInfoFormat.lensSummary(
                    lensModel: exif?.lensModel, cameraModel: exif?.model, focal: focal, aperture: aperture
                )
                exifItems = [
                    exif?.iso.map { "ISO \($0)" }, focal, aperture, exif?.exposureTime.map { "\($0) s" }
                ].compactMap { $0 }
                if let latitude = exif?.latitude, let longitude = exif?.longitude {
                    showLocation(CLLocation(latitude: latitude, longitude: longitude))
                }
            } catch {
                guard assetContentGeneration == contentGeneration else { return }
                logWarning("Server photo details failed to load: \(error.localizedDescription)", category: .api)
                didServerDetailsFail = true
                // Opening the panel again retries.
                panelDetailsGeneration = nil
            }
            isFileInfoLoaded = true
            isExifLoaded = true
        }
    }

    private func showLocation(_ newLocation: CLLocation?) {
        let contentGeneration = assetContentGeneration
        location = newLocation
        if let loc = newLocation {
            Task.detached(priority: .utility) {
                let geocoder = CLGeocoder()
                do {
                    let placemarks = try await geocoder.reverseGeocodeLocation(loc)
                    if let placemark = placemarks.first {
                        let district = [placemark.locality, placemark.subLocality]
                            .compactMap { $0 }.joined(separator: " - ")
                        let locationString = district.isEmpty
                            ? [placemark.locality, placemark.administrativeArea, placemark.country]
                                .compactMap { $0 }.joined(separator: ", ")
                            : district
                        guard !locationString.isEmpty else { return }
                        await MainActor.run {
                            guard self.assetContentGeneration == contentGeneration else { return }
                            self.locationName = locationString
                        }
                    }
                } catch { }
            }
        }
    }

    private func loadCameraDetails(for asset: PHAsset) {
        let contentGeneration = assetContentGeneration
        panelMetadataTask?.cancel()
        panelMetadataTask = Task.detached(priority: .userInitiated) {
            // Only the header is needed: stream it and stop once EXIF is found.
            // requestContentEditingInput and full-file copies lagged by seconds on
            // large RAW+JPEG assets.
            let resources = PHAssetResource.assetResources(for: asset)
            let photoResource = resources.first { $0.type == .photo }
                ?? resources.first { $0.type == .alternatePhoto }
            var metadata: [String: Any] = [:]
            if let photoResource {
                metadata = await ResourceMetadataReader.properties(of: photoResource)
            }
            guard !Task.isCancelled else { return }
            
            let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
            let tiff = metadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
            
            let focal = ((exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Double)
                ?? (exif[kCGImagePropertyExifFocalLength as String] as? Double)).map { Int($0.rounded()) }
            let fNumber = exif[kCGImagePropertyExifFNumber as String] as? Double
            let exposureTime = (exif[kCGImagePropertyExifExposureTime as String] as? Double).flatMap { $0 > 0 ? $0 : nil }
            let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int])?.first
            let bias = exif[kCGImagePropertyExifExposureBiasValue as String] as? Double
            
            var items: [String] = []
            if let iso { items.append("ISO \(iso)") }
            if let focal { items.append("\(focal) mm") }
            if let bias { items.append(PhotoInfoFormat.exposureBias(bias)) }
            if let fNumber { items.append(PhotoInfoFormat.aperture(fNumber)) }
            if let exposureTime { items.append(PhotoInfoFormat.shutter(exposureTime)) }
            
            let make = tiff[kCGImagePropertyTIFFMake as String] as? String
            let model = tiff[kCGImagePropertyTIFFModel as String] as? String
            let lensSummary = PhotoInfoFormat.lensSummary(
                lensModel: exif[kCGImagePropertyExifLensModel as String] as? String, cameraModel: model,
                focal: focal.map { "\($0) mm" }, aperture: fNumber.map(PhotoInfoFormat.aperture)
            )
            
            let finalItems = items
            let finalCamera = PhotoInfoFormat.cameraName(make: make, model: model)
            await MainActor.run {
                guard self.assetContentGeneration == contentGeneration else { return }
                self.exifItems = finalItems
                self.cameraInfo = finalCamera
                self.lensSummary = lensSummary
                self.isExifLoaded = true
            }
        }
    }
    
    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        if minutes >= 60 {
            let hours = minutes / 60
            let remainingMinutes = minutes % 60
            return String(format: "%d:%02d:%02d", hours, remainingMinutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
    
}

private extension View {
    func infoCardRow() -> some View {
        padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum PhotoInfoFormat {
    /// "1.78", "2.8", "2": at most two decimals, trailing zeros trimmed, locale-independent.
    static func trimmed(_ value: Double) -> String {
        var s = String(format: "%.2f", value)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }
    static func cameraName(make: String?, model: String?) -> String? {
        guard let model else { return nil }
        guard let make, !model.lowercased().contains(make.lowercased()) else { return model }
        return "\(make) \(model)"
    }
    /// Built-in phone lens models repeat the camera name and focal data; only a distinct lens name adds information.
    static func lensSummary(lensModel: String?, cameraModel: String?, focal: String?, aperture: String?) -> String? {
        if let lensModel, !(cameraModel.map { lensModel.hasPrefix($0) } ?? false) { return lensModel }
        let short = [focal, aperture].compactMap { $0 }.joined(separator: " ")
        return short.isEmpty ? nil : short
    }
    static func aperture(_ fNumber: Double) -> String { "ƒ\(trimmed(fNumber))" }
    static func shutter(_ seconds: Double) -> String {
        seconds >= 1 ? "\(trimmed(seconds)) s" : "1/\(Int((1 / seconds).rounded())) s"
    }
    static func exposureBias(_ ev: Double) -> String {
        let rounded = (ev * 100).rounded() / 100
        return rounded == 0 ? "0 ev" : "\(rounded > 0 ? "+" : "-")\(trimmed(abs(rounded))) ev"
    }
    /// Floored like Photos (6048x8064 -> "48 MP"); nil below 1 MP.
    static func megapixels(width: Int, height: Int) -> String? {
        let mp = width * height / 1_000_000
        return mp >= 1 ? "\(mp) MP" : nil
    }
    static func formatBadge(fileName: String?) -> String? {
        guard let ext = fileName.map({ ($0 as NSString).pathExtension.uppercased() }), !ext.isEmpty else { return nil }
        switch ext {
        case "HEIC", "HEIF": return "HEIF"
        case "JPG", "JPEG": return "JPEG"
        default: return ext
        }
    }
}

// MARK: - LocationMapView

struct LocationMapView: View {
    let coordinate: CLLocationCoordinate2D
    var locationName: String?
    var thumbnail: UIImage?
    
    var body: some View {
        VStack(spacing: 0) {
            Map(initialPosition: .region(MKCoordinateRegion(
                    center: coordinate,
                    span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01))),
                interactionModes: []) {
                Annotation("", coordinate: coordinate, anchor: .bottom) { pin }
            }
            .frame(height: 160)
            
            HStack(spacing: 6) {
                Text(locationName ?? formatCoordinates(coordinate))
                    .font(.callout)
                    .foregroundColor(.accentColor)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            openInMaps()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(locationName ?? formatCoordinates(coordinate))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { openInMaps() }
    }
    
    @ViewBuilder
    private var pin: some View {
        if let thumbnail {
            Image(uiImage: thumbnail)
                .resizable()
                .scaledToFill()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(3)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                .shadow(radius: 2)
        } else {
            Image(systemName: "mappin.circle.fill")
                .font(.system(size: 30))
                .foregroundStyle(.white, .red)
        }
    }
    
    private func formatCoordinates(_ c: CLLocationCoordinate2D) -> String {
        let latDir = c.latitude >= 0 ? "N" : "S"
        let lonDir = c.longitude >= 0 ? "E" : "W"
        return String(format: "%.4f° %@, %.4f° %@", abs(c.latitude), latDir, abs(c.longitude), lonDir)
    }
    
    private func openInMaps() {
        let placemark = MKPlacemark(coordinate: coordinate)
        let mapItem = MKMapItem(placemark: placemark)
        mapItem.name = locationName
        mapItem.openInMaps(launchOptions: [
            MKLaunchOptionsMapCenterKey: NSValue(mkCoordinate: coordinate),
            MKLaunchOptionsMapSpanKey: NSValue(mkCoordinateSpan: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01))
        ])
    }
}

// MARK: - Preview
#Preview {
    @Previewable @State var isPresented = true
    
    ZStack {
        Color.gray
        if isPresented {
            Text(L10n.PhotoDetail.previewRequiresAssets)
                .foregroundColor(.white)
        }
    }
}
