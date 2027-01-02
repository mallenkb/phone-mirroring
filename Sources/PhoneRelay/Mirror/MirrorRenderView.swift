import AppKit
import AVFoundation
import CoreMedia
import SwiftUI

/// An NSView whose backing layer is an `AVSampleBufferDisplayLayer`. The
/// MirrorSession enqueues each compressed `CMSampleBuffer` and the view paints
/// the latest frame at display refresh rate, in-process — no AX dance, no
/// second NSWindow.
///
/// Also captures mouse and keyboard events and hands them to the session so
/// they can be forwarded to the device over scrcpy's control socket.
final class MirrorRenderView: NSView {
    enum PointerKind { case down, dragged, up, moved, scroll }

    struct PointerEvent {
        var kind: PointerKind
        /// 0..1 coordinates relative to the rendered video frame.
        var normalized: CGPoint
        var scrollDX: CGFloat
        var scrollDY: CGFloat
        var phase: NSEvent.Phase = []
        var momentum: NSEvent.Phase = []
    }

    let sampleBufferDisplayLayer = AVSampleBufferDisplayLayer()
    private let touchOverlayLayer = CALayer()
    /// After a flush we drop non-keyframe samples until the next IDR so the
    /// decoder can resync cleanly instead of stalling on a black frame.
    private var awaitingKeyFrameAfterFlush = false
    private let loadingView = MirrorLoadingView()
    private let lockedView = MirrorLockedView()
    private var aspect: CGSize = .zero
    private var trackingArea: NSTrackingArea?
    private var performanceLabel: NSTextField?

    func setPerformanceText(_ text: String?) {
        guard let text else {
            performanceLabel?.removeFromSuperview()
            performanceLabel = nil
            return
        }
        if performanceLabel == nil {
            let label = MirrorPerformanceLabel(labelWithString: "")
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            label.alignment = .center
            label.textColor = .white
            label.backgroundColor = NSColor.black.withAlphaComponent(0.78)
            label.drawsBackground = true
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label, positioned: .below, relativeTo: lockedView)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: centerXAnchor),
                label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
                label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor),
                label.heightAnchor.constraint(equalToConstant: 20)
            ])
            performanceLabel = label
        }
        performanceLabel?.stringValue = text
    }

    private var tickAction: (() -> Void)?
    private var invalidateTick: (() -> Void)?
    private var tickFallback: DispatchWorkItem?

    @available(macOS 14.0, *)
    func onNextDisplayTick(_ action: @escaping () -> Void) {
        guard tickAction == nil else { return }
        tickAction = action
        if invalidateTick == nil {
            let link = displayLink(target: self, selector: #selector(displayTick(_:)))
            link.add(to: .main, forMode: .common)
            invalidateTick = { link.invalidate() }
        }
        // Occluded windows may stop receiving display callbacks.
        let fallback = DispatchWorkItem { [weak self] in self?.finishDisplayTick() }
        tickFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025, execute: fallback)
    }

    @available(macOS 14.0, *)
    @objc private func displayTick(_ link: CADisplayLink) {
        if tickAction == nil { cancelDisplayTick() } else { finishDisplayTick() }
    }

    private func finishDisplayTick() {
        tickFallback?.cancel()
        tickFallback = nil
        let action = tickAction
        tickAction = nil
        action?()
    }

    func cancelDisplayTick() {
        invalidateTick?()
        invalidateTick = nil
        tickFallback?.cancel()
        tickFallback = nil
        tickAction = nil
    }
    private var hasRenderedFirstFrame = false
    private var firstFrameReadyToDisplay = false
    private var loadingStartedAt = Date()
    private(set) var isShowingDeviceLocked = false
    var cornerRadius: CGFloat = 0 {
        didSet { applyCornerMask() }
    }

    var onPointerEvent: ((PointerEvent) -> Void)?
    var onKeyEvent: ((NSEvent) -> Void)?
    var onMouseMoved: ((NSEvent) -> Void)?
    /// Files dropped onto the mirror — `.apk`s are installed, everything else is
    /// pushed to the phone's Download folder.
    var onDropFiles: (([URL]) -> Void)?
    /// A web link dropped onto the mirror opens on the phone.
    var onDropLink: ((URL) -> Void)?
    /// Text dropped onto the mirror goes into the phone's focused field.
    var onDropText: ((String) -> Void)?
    /// Right-click anywhere on the phone's screen.
    var onBack: (() -> Void)?
    private var dropOverlay: MirrorDropOverlayView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        layer?.addSublayer(sampleBufferDisplayLayer)
        layer?.addSublayer(touchOverlayLayer)
        sampleBufferDisplayLayer.videoGravity = .resize
        sampleBufferDisplayLayer.backgroundColor = NSColor.black.cgColor
        sampleBufferDisplayLayer.actions = [
            "bounds": NSNull(),
            "frame": NSNull(),
            "position": NSNull()
        ]
        touchOverlayLayer.actions = [
            "bounds": NSNull(),
            "frame": NSNull(),
            "position": NSNull()
        ]
        registerForDraggedTypes(MirrorDrop.pasteboardTypes)
        setupLoadingView()
        setupLockedView()
        applyCornerMask()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let drop = acceptedDrop(from: sender) else { return [] }
        showDropOverlay(for: drop)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { hideDropOverlay() }
    override func draggingEnded(_ sender: NSDraggingInfo) { hideDropOverlay() }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        acceptedDrop(from: sender) != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        hideDropOverlay()
        guard let drop = acceptedDrop(from: sender) else { return false }
        perform(drop)
        return true
    }

    func perform(_ drop: MirrorDrop) {
        switch drop {
        case .files(let urls): onDropFiles?(urls)
        case .link(let url): onDropLink?(url)
        case .text(let text): onDropText?(text)
        }
    }

    /// Links and text act on the phone's screen, so a locked phone refuses
    /// them like any other input. Copying files works either way.
    private func acceptedDrop(from sender: NSDraggingInfo) -> MirrorDrop? {
        guard let drop = MirrorDrop(pasteboard: sender.draggingPasteboard) else { return nil }
        if case .files = drop { return drop }
        return isShowingDeviceLocked ? nil : drop
    }

    func showDropOverlay(for drop: MirrorDrop) {
        hideDropOverlay()
        guard let overlay = MirrorDropOverlayView(drop: drop, cornerRadius: cornerRadius) else { return }
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        addSubview(overlay)
        dropOverlay = overlay
    }

    private func hideDropOverlay() {
        dropOverlay?.removeFromSuperview()
        dropOverlay = nil
    }

    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelDisplayTick() }
        window?.makeFirstResponder(self)
        updateVideoLayerFrame()
    }

    override func layout() {
        super.layout()
        updateVideoLayerFrame()
        loadingView.frame = bounds
        lockedView.frame = bounds
        touchOverlayLayer.frame = bounds
        applyCornerMask()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // inVisibleRect follows the view through live resize.
        guard trackingArea == nil else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    /// The display layer rejected or failed to decode what it was given.
    var hasDisplayFailure: Bool { sampleBufferDisplayLayer.status == .failed }

    func enqueue(_ sample: CMSampleBuffer, isKeyFrame: Bool) {
        if sampleBufferDisplayLayer.status == .failed {
            // A flush resets the decoder, which can then only resume from a
            // keyframe (IDR). Feeding it a P-frame first leaves the screen black
            // until the next keyframe and can re-fail the layer, so wait for one.
            sampleBufferDisplayLayer.flush()
            awaitingKeyFrameAfterFlush = true
        }
        if awaitingKeyFrameAfterFlush {
            guard isKeyFrame else { return }
            awaitingKeyFrameAfterFlush = false
        }
        sampleBufferDisplayLayer.enqueue(sample)
        hideLoadingViewIfNeeded()
    }

    /// Queue the frame that triggers the chooser-to-mirror transition without
    /// exposing the mirror's separate three-second loading treatment. The hosted
    /// path installs this renderer as the window content before queuing, so the
    /// saved chooser cannot obscure accepted phone pixels.
    func enqueueFirstVisibleFrame(_ sample: CMSampleBuffer, isKeyFrame: Bool) {
        enqueue(sample, isKeyFrame: isKeyFrame)
        // A failed display layer can reject a non-keyframe while it waits to
        // resynchronize. In that rare case, retain the loading treatment rather
        // than exposing a black renderer as though a frame had been accepted.
        guard firstFrameReadyToDisplay else { return }
        loadingView.layer?.removeAllAnimations()
        loadingView.alphaValue = 0
        loadingView.isHidden = true
        hasRenderedFirstFrame = true
    }

    func setStreamSize(width: UInt32, height: UInt32) {
        aspect = CGSize(width: CGFloat(width), height: CGFloat(height))
        needsLayout = true
        updateVideoLayerFrame()
    }

    func setLoadingDeviceName(_ deviceName: String) {
        loadingView.deviceName = deviceName
    }

    func setLoadingText(statusText: String, deviceName: String) {
        loadingView.statusText = statusText
        loadingView.deviceName = deviceName
    }

    func setDeviceLocked(_ locked: Bool) {
        guard isShowingDeviceLocked != locked else { return }
        isShowingDeviceLocked = locked
        lockedView.isHidden = !locked
        sampleBufferDisplayLayer.isHidden = locked
        touchOverlayLayer.isHidden = locked
    }

    // The window already tracks the stream aspect. Fit a second time only
    // when fullscreen gives the surface a different aspect from the phone.
    var fitsFullscreen = false {
        didSet { updateVideoLayerFrame() }
    }

    /// Lets the windowed mirror crop the black rows scrcpy's rounding leaves
    /// in the stream. Fullscreen is black around the picture, so they don't show.
    var displayGeometry: MirrorDisplayGeometry? {
        didSet { updateVideoLayerFrame() }
    }

    /// Where the whole stream lands, bars included. Windowed, the bars fall
    /// outside the view; touches map through the same rect, so they stay aligned.
    private var renderedVideoRect: CGRect {
        fitsFullscreen
            ? Self.fittedVideoRect(for: aspect, in: bounds)
            : Self.videoFrame(for: bounds, stream: aspect, letterbox: displayGeometry?.letterbox(in: aspect) ?? .zero)
    }

    func updateVideoLayerFrame() {
        let frame = fitsFullscreen ? bounds : renderedVideoRect
        let gravity: AVLayerVideoGravity = fitsFullscreen ? .resizeAspect : .resize
        guard sampleBufferDisplayLayer.frame != frame || sampleBufferDisplayLayer.videoGravity != gravity
                || touchOverlayLayer.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sampleBufferDisplayLayer.videoGravity = gravity
        sampleBufferDisplayLayer.frame = frame
        touchOverlayLayer.frame = bounds
        CATransaction.commit()
    }

    func showTouchIndicator(
        at normalized: CGPoint,
        intensity: CGFloat = 1,
        size: ScreenRecordingTouchSize = .max
    ) {
        guard aspect.width > 0, aspect.height > 0, bounds.width > 0, bounds.height > 0 else { return }
        let renderedFrame = renderedVideoRect
        guard renderedFrame.width > 0, renderedFrame.height > 0 else { return }

        let clampedX = min(1, max(0, normalized.x))
        let clampedY = min(1, max(0, normalized.y))
        let clampedIntensity = min(1, max(0.25, intensity))
        let diameter = max(
            size.minimumDiameter,
            min(renderedFrame.width, renderedFrame.height) * size.liveDiameterScale
        )
        let dot = CALayer()
        dot.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        dot.position = CGPoint(
            x: renderedFrame.minX + clampedX * renderedFrame.width,
            y: renderedFrame.minY + (1 - clampedY) * renderedFrame.height
        )
        dot.cornerRadius = diameter / 2
        dot.backgroundColor = NSColor.white.withAlphaComponent(0.32 * clampedIntensity).cgColor
        dot.borderColor = NSColor.white.withAlphaComponent(0.92 * clampedIntensity).cgColor
        dot.borderWidth = max(2, diameter * 0.07)
        dot.opacity = 0
        touchOverlayLayer.addSublayer(dot)

        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [0, min(1, 0.95 * clampedIntensity), min(0.68, 0.58 * clampedIntensity), 0]
        opacity.keyTimes = [0, 0.16, 0.46, 1]

        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [0.34, 0.82, 1.16, 1.58]
        scale.keyTimes = [0, 0.18, 0.48, 1]

        let group = CAAnimationGroup()
        group.animations = [opacity, scale]
        group.duration = clampedIntensity >= 0.9 ? 0.62 : 0.42
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .both
        dot.add(group, forKey: "recording-touch-indicator")

        DispatchQueue.main.asyncAfter(deadline: .now() + group.duration + 0.05) { [weak dot] in
            dot?.removeFromSuperlayer()
        }
    }

    private func applyCornerMask() {
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = cornerRadius > 0
        layer?.setValue("continuous", forKey: "cornerCurve")
        sampleBufferDisplayLayer.cornerRadius = 0
        sampleBufferDisplayLayer.masksToBounds = false
        loadingView.layer?.cornerRadius = cornerRadius
        loadingView.layer?.masksToBounds = cornerRadius > 0
        loadingView.layer?.setValue("continuous", forKey: "cornerCurve")
        lockedView.cornerRadius = cornerRadius
    }

    private func setupLoadingView() {
        loadingStartedAt = Date()
        loadingView.frame = bounds
        loadingView.autoresizingMask = [.width, .height]
        loadingView.alphaValue = 1
        loadingView.startProgress(duration: 3)
        addSubview(loadingView)
    }

    private func setupLockedView() {
        lockedView.frame = bounds
        lockedView.autoresizingMask = [.width, .height]
        lockedView.isHidden = true
        addSubview(lockedView, positioned: .above, relativeTo: loadingView)
    }

    private func hideLoadingViewIfNeeded() {
        guard !hasRenderedFirstFrame, !firstFrameReadyToDisplay else { return }
        firstFrameReadyToDisplay = true
        let elapsed = Date().timeIntervalSince(loadingStartedAt)
        let remaining = max(0, 3 - elapsed)
        if remaining > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
                self?.finishHidingLoadingView()
            }
            return
        }
        finishHidingLoadingView()
    }

    private func finishHidingLoadingView() {
        guard !hasRenderedFirstFrame else { return }
        hasRenderedFirstFrame = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.24
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            loadingView.animator().alphaValue = 0
        } completionHandler: { [weak loadingView] in
            loadingView?.isHidden = true
        }
    }

    // MARK: - Input

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        emit(event, kind: .down)
    }
    override func mouseDragged(with event: NSEvent) { emit(event, kind: .dragged) }
    override func mouseUp(with event: NSEvent) { emit(event, kind: .up) }
    override func rightMouseDown(with event: NSEvent) {
        guard !isShowingDeviceLocked, normalizedPoint(for: event) != nil else { return }
        window?.makeFirstResponder(self)
        onBack?()
    }
    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?(event)
    }
    override func scrollWheel(with event: NSEvent) {
        guard !isShowingDeviceLocked else { return }
        let ending = !event.phase.intersection([.ended, .cancelled]).isEmpty
        guard let point = normalizedPoint(for: event) ?? (ending ? .zero : nil) else { return }
        let deltas = Self.deviceScrollDeltas(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            modifierFlags: event.modifierFlags
        )
        onPointerEvent?(PointerEvent(
            kind: .scroll,
            normalized: point,
            scrollDX: deltas.x,
            scrollDY: deltas.y,
            phase: event.phase,
            momentum: event.momentumPhase
        ))
    }
    override func keyDown(with event: NSEvent) {
        guard !isShowingDeviceLocked else { return }
        onKeyEvent?(event)
    }
    override func keyUp(with event: NSEvent) {
        guard !isShowingDeviceLocked else { return }
        onKeyEvent?(event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = MirrorSession.shortcutModifiers(of: event)
        if flags.contains(.command) {
            // ⌘V pastes the Mac clipboard into the phone; ⌘L toggles the phone
            // display; editing shortcuts map to Android Ctrl equivalents; let
            // every other command shortcut (⌘Q, app menu, etc.) bubble up.
            if flags == .command,
               (["a", "c", "l", "v", "x", "z"].contains(event.charactersIgnoringModifiers?.lowercased())
                || event.keyCode == 0x24
                || event.keyCode == 0x4C) {
                onKeyEvent?(event)
                return true
            }
            return false
        }
        onKeyEvent?(event)
        return true
    }

    private func emit(_ event: NSEvent, kind: PointerKind) {
        guard !isShowingDeviceLocked else { return }
        guard let point = normalizedPoint(for: event) else { return }
        onPointerEvent?(PointerEvent(kind: kind, normalized: point, scrollDX: 0, scrollDY: 0))
    }

    nonisolated static func deviceScrollDeltas(
        deltaX: CGFloat,
        deltaY: CGFloat,
        modifierFlags: NSEvent.ModifierFlags
    ) -> (x: CGFloat, y: CGFloat) {
        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.shift), abs(deltaY) > abs(deltaX) {
            return (deltaY, 0)
        }
        return (deltaX, deltaY)
    }

    /// Map the cursor position from view coordinates into the video's own
    /// 0..1 coordinate system, accounting for letterbox bands when the
    /// window aspect doesn't match the stream aspect.
    private func normalizedPoint(for event: NSEvent) -> CGPoint? {
        guard aspect.width > 0, aspect.height > 0 else { return nil }
        let local = convert(event.locationInWindow, from: nil)
        let renderedFrame = renderedVideoRect
        let nx = (local.x - renderedFrame.minX) / max(renderedFrame.width, 1)
        let ny = 1 - (local.y - renderedFrame.minY) / max(renderedFrame.height, 1)
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
        return CGPoint(x: nx, y: ny)
    }

    static func fittedVideoRect(for aspect: CGSize, in bounds: CGRect) -> CGRect {
        guard aspect.width > 0, aspect.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }

        let videoAspect = aspect.width / aspect.height
        let boundsAspect = bounds.width / bounds.height
        var fittedSize = bounds.size

        if boundsAspect > videoAspect {
            fittedSize.width = bounds.height * videoAspect
        } else {
            fittedSize.height = bounds.width / videoAspect
        }

        let origin = CGPoint(
            x: bounds.minX + (bounds.width - fittedSize.width) / 2,
            y: bounds.minY + (bounds.height - fittedSize.height) / 2
        )
        return CGRect(origin: origin, size: fittedSize)
    }

    static func videoFrame(
        for bounds: CGRect, stream: CGSize = .zero, letterbox: CGSize = .zero
    ) -> CGRect {
        // Half a pixel more keeps black from blending into the edge when scaled.
        func overscan(_ bar: CGFloat, _ length: CGFloat, _ visible: CGFloat) -> CGFloat {
            guard bar > 0 else { return 0 }
            let crop = bar + 0.5
            return length > crop * 2 ? visible * crop / (length - crop * 2) : 0
        }
        return bounds.insetBy(
            dx: -overscan(letterbox.width, stream.width, bounds.width),
            dy: -overscan(letterbox.height, stream.height, bounds.height)
        )
    }
}

final class MirrorLoadingView: NSView {
    private let gradientLayer = CAGradientLayer()
    private let progressText = LoadingProgressTextView(deviceName: "Android Device")

    var cornerRadius: CGFloat = 0 {
        didSet { applyCornerMask() }
    }

    var statusText: String = "Connecting to" {
        didSet { progressText.statusText = statusText }
    }

    var repeatsProgress = false

    var deviceName: String = "" {
        didSet {
            let trimmedName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            progressText.deviceName = trimmedName
            fitDeviceName()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitDeviceName()
    }

    private func fitDeviceName() {
        progressText.fitDeviceName(toWidth: bounds.width - 48)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        CATransaction.commit()
        // AppKit is already laying out this subtree. Forcing a nested layout
        // here triggers `_NSDetectedLayoutRecursion` and can stall the mirror
        // window while it is transitioning from its loading surface.
        applyCornerMask()
    }

    func startProgress(duration: TimeInterval, repeats: Bool = false) {
        repeatsProgress = repeats
        progressText.startProgress(duration: duration, repeats: repeats)
    }

    private func setupView() {
        wantsLayer = true
        layer = CALayer()
        applyCornerMask()
        let deepCyan = PhoneRelayBrand.deepCyanNSColor.cgColor
        gradientLayer.colors = [
            deepCyan,
            deepCyan,
            deepCyan
        ]
        gradientLayer.locations = [0, 0.46, 1]
        gradientLayer.startPoint = CGPoint(x: 0.06, y: 1)
        gradientLayer.endPoint = CGPoint(x: 0.96, y: 0)
        layer?.addSublayer(gradientLayer)

        progressText.translatesAutoresizingMaskIntoConstraints = false
        addSubview(progressText)

        NSLayoutConstraint.activate([
            progressText.centerXAnchor.constraint(equalTo: centerXAnchor),
            progressText.centerYAnchor.constraint(equalTo: centerYAnchor),
            progressText.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            progressText.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24)
        ])
    }

    private func applyCornerMask() {
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = cornerRadius > 0
        layer?.setValue("continuous", forKey: "cornerCurve")
    }
}

private final class LoadingProgressTextView: NSView {
    private let baseStack = NSStackView()
    private let fillStack = NSStackView()
    private let baseStatusLabel = NSTextField(labelWithString: "Connecting to")
    private let baseDeviceLabel: NSTextField
    private let fillStatusLabel = NSTextField(labelWithString: "Connecting to")
    private let fillDeviceLabel: NSTextField
    private let fillContainer = NSView()
    private var fillExtentConstraint: NSLayoutConstraint?
    private var progressTimer: Timer?
    private var progress: CGFloat = 0 {
        didSet { updateProgress() }
    }

    var deviceName: String {
        get { baseDeviceLabel.stringValue }
        set {
            baseDeviceLabel.stringValue = newValue
            fillDeviceLabel.stringValue = newValue
            let hidesDeviceName = newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            baseDeviceLabel.isHidden = hidesDeviceName
            fillDeviceLabel.isHidden = hidesDeviceName
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    private static let largestDeviceFontSize: CGFloat = 42
    private static let smallestDeviceFontSize: CGFloat = 22

    private static func deviceFont(ofSize size: CGFloat) -> NSFont {
        .systemFont(ofSize: size, weight: .heavy)
    }

    /// Shrinks a long phone name to fit, and cuts it off if it's still too long.
    func fitDeviceName(toWidth width: CGFloat) {
        guard width > 0 else { return }
        let fullWidth = (deviceName as NSString).size(
            withAttributes: [.font: Self.deviceFont(ofSize: Self.largestDeviceFontSize)]
        ).width + 6
        let size = max(
            Self.smallestDeviceFontSize,
            min(Self.largestDeviceFontSize, (Self.largestDeviceFontSize * width / fullWidth).rounded(.down))
        )
        guard baseDeviceLabel.font?.pointSize != size else { return }
        baseDeviceLabel.font = Self.deviceFont(ofSize: size)
        fillDeviceLabel.font = Self.deviceFont(ofSize: size)
        invalidateIntrinsicContentSize()
    }

    var statusText: String {
        get { baseStatusLabel.stringValue }
        set {
            baseStatusLabel.stringValue = newValue
            fillStatusLabel.stringValue = newValue
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    init(deviceName: String) {
        baseDeviceLabel = NSTextField(labelWithString: deviceName)
        fillDeviceLabel = NSTextField(labelWithString: deviceName)
        super.init(frame: .zero)
        setupView()
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        baseStack.intrinsicContentSize
    }

    override func layout() {
        super.layout()
        updateProgress()
    }

    func startProgress(duration: TimeInterval, repeats: Bool = false) {
        progressTimer?.invalidate()
        progress = 0
        let startedAt = Date()
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            let elapsed = Date().timeIntervalSince(startedAt)
            if repeats {
                self.progress = max(0, min(1, elapsed.truncatingRemainder(dividingBy: duration) / duration))
            } else {
                self.progress = min(1, max(0, elapsed / duration))
            }
            if !repeats, self.progress >= 1 {
                timer.invalidate()
                self.progressTimer = nil
            }
        }
        progressTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func setupView() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        [baseStatusLabel, fillStatusLabel].forEach { label in
            label.font = .systemFont(ofSize: 19, weight: .semibold)
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.translatesAutoresizingMaskIntoConstraints = false
        }
        [baseDeviceLabel, fillDeviceLabel].forEach { label in
            label.font = Self.deviceFont(ofSize: Self.largestDeviceFontSize)
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.translatesAutoresizingMaskIntoConstraints = false
        }
        // A label that resists being squeezed makes macOS widen the window to
        // fit it, which leaves black bars beside the phone, even once hidden.
        [baseStatusLabel, fillStatusLabel, baseDeviceLabel, fillDeviceLabel].forEach {
            $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        [baseStatusLabel, baseDeviceLabel].forEach {
            $0.textColor = NSColor.white.withAlphaComponent(0.34)
        }
        fillStatusLabel.textColor = NSColor.white.withAlphaComponent(0.86)
        fillDeviceLabel.textColor = NSColor.white.withAlphaComponent(0.92)

        [baseStack, fillStack].forEach { stack in
            stack.orientation = .vertical
            stack.alignment = .centerX
            stack.spacing = 6
            stack.translatesAutoresizingMaskIntoConstraints = false
        }
        baseStack.addArrangedSubview(baseStatusLabel)
        baseStack.addArrangedSubview(baseDeviceLabel)
        fillStack.addArrangedSubview(fillStatusLabel)
        fillStack.addArrangedSubview(fillDeviceLabel)

        fillContainer.translatesAutoresizingMaskIntoConstraints = false
        fillContainer.wantsLayer = true
        fillContainer.layer?.masksToBounds = true

        addSubview(baseStack)
        addSubview(fillContainer)
        fillContainer.addSubview(fillStack)

        fillExtentConstraint = fillContainer.heightAnchor.constraint(equalToConstant: 0)
        fillExtentConstraint?.isActive = true

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalTo: baseStack.widthAnchor),
            heightAnchor.constraint(equalTo: baseStack.heightAnchor),

            baseStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            baseStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            baseStack.topAnchor.constraint(equalTo: topAnchor),
            baseStack.bottomAnchor.constraint(equalTo: bottomAnchor),

            fillContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            fillContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            fillContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            fillStack.leadingAnchor.constraint(equalTo: fillContainer.leadingAnchor),
            fillStack.bottomAnchor.constraint(equalTo: fillContainer.bottomAnchor),
            fillStack.widthAnchor.constraint(equalTo: baseStack.widthAnchor),
            fillStack.heightAnchor.constraint(equalTo: baseStack.heightAnchor)
        ])
    }

    private func updateProgress() {
        fillExtentConstraint?.constant = bounds.height * progress
    }
}

private final class MirrorPerformanceLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
