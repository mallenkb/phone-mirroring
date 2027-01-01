import AppKit
import Combine
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        FigmaMirrorExperienceView()
            .environmentObject(model)
            .background(WindowRegistrationView(model: model))
    }
}

/// Registers the host window with AppModel so it can be reopened when a mirror
/// session ends. This window is always the phone/mirror window — the first-run
/// onboarding lives in its own separate window and never touches this one.
struct WindowRegistrationView: NSViewRepresentable {
    @ObservedObject var model: AppModel

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            configure(window: view.window, coordinator: context.coordinator)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            configure(window: nsView.window, coordinator: context.coordinator)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    private func configure(window: NSWindow?, coordinator: Coordinator) {
        guard let window else { return }
        model.registerConnectionWindow(window)
        // While the mirror root is cross-fading above the chooser, SwiftUI stays
        // mounted underneath it. Published model updates can therefore revisit
        // this representable; do not reapply the chooser's fixed size/style over
        // the active mirror window. The mirror controller owns those policies
        // until the session returns to the chooser state.
        if model.isMirroring {
            coordinator.setMirroring(true)
            return
        }
        configurePhoneWindow(window, coordinator: coordinator)
    }

    private func configurePhoneWindow(_ window: NSWindow, coordinator: Coordinator) {
        window.styleMask.remove(.titled)
        window.styleMask.remove(.resizable)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.hasShadow = false
        window.isMovableByWindowBackground = true
        window.backgroundColor = .clear
        applySize(AppModel.onboardingWindowSize, to: window)
        Self.applyPhoneWindowMask(to: window)
        coordinator.installOrUpdate(parent: window, model: model)
        coordinator.setMirroring(model.isMirroring)
    }

    private func applySize(_ size: NSSize, to window: NSWindow) {
        if window.contentView?.frame.size != size {
            let currentCenter = NSPoint(x: window.frame.midX, y: window.frame.midY)
            window.setFrame(
                NSRect(
                    x: currentCenter.x - size.width / 2,
                    y: currentCenter.y - size.height / 2,
                    width: size.width,
                    height: size.height
                ),
                display: false,
                animate: false
            )
        }
        window.minSize = size
        window.contentMinSize = size
        window.maxSize = size
        window.contentMaxSize = size
    }

    static func applyPhoneWindowMask(to window: NSWindow) {
        let radius = MirrorContentWindowController.onboardingCornerRadius()
        window.contentView?.wantsLayer = true
        window.contentView?.layer?.cornerRadius = radius
        window.contentView?.layer?.masksToBounds = true
        window.contentView?.layer?.setValue("continuous", forKey: "cornerCurve")
    }

    @MainActor
    final class Coordinator {
        private let chromeBar = MirrorChromeBar()
        private weak var parentWindow: NSWindow?
        private var toolbarWindow: NSWindow?
        /// Non-nil while the toolbar uses `MirrorChromeStyle.framed`.
        private var framedChromeView: MirrorFramedChromeView?
        private var alwaysOnTopToolbarCancellable: AnyCancellable?
        private var chromeBarVisibilityCancellable: AnyCancellable?
        private var chromeStyleCancellable: AnyCancellable?
        private var revealMonitors: [Any] = []
        private var windowObservers: [NSObjectProtocol] = []
        private var hideWorkItem: DispatchWorkItem?
        private var chromeVisible = false
        private var isDraggingChrome = false
        private var isPointerInTopZone = false
        private var isMirroring = false
        private var chromeBarVisibility: MirrorChromeBarVisibility = .onHover
        private let onboardingPhoneAspect: CGFloat = MirrorContentWindowController.defaultMirrorAspect
        private var onboardingReferenceHeight: CGFloat { AppModel.onboardingWindowSize.height }

        func installOrUpdate(parent: NSWindow, model: AppModel) {
            if parentWindow !== parent || toolbarWindow == nil {
                uninstall()
                install(parent: parent, model: model)
            }

            let deviceName = model.connectionWindowTitle
            parent.title = deviceName
            toolbarWindow?.title = deviceName
            chromeBar.setDeviceName(deviceName)
            repositionToolbarWindow()
        }

        func setMirroring(_ mirroring: Bool) {
            guard isMirroring != mirroring else { return }
            isMirroring = mirroring
            if mirroring {
                hideChromeImmediately()
                stopRevealMonitoring()
                toolbarWindow?.orderOut(nil)
            } else {
                startRevealMonitoring()
                applyChromeBarVisibility()
            }
        }

        func uninstall() {
            if let toolbarWindow {
                parentWindow?.removeChildWindow(toolbarWindow)
                toolbarWindow.close()
            }
            removeWindowObservers()
            stopRevealMonitoring()
            hideWorkItem?.cancel()
            hideWorkItem = nil
            chromeVisible = false
            isDraggingChrome = false
            isPointerInTopZone = false
            toolbarWindow = nil
            parentWindow = nil
            alwaysOnTopToolbarCancellable = nil
            chromeBarVisibilityCancellable = nil
            chromeStyleCancellable = nil
            framedChromeView = nil
            chromeBar.removeFromSuperview()
        }

        private func install(parent: NSWindow, model: AppModel) {
            parentWindow = parent
            chromeBarVisibility = model.mirrorChromeBarVisibility
            let isFramed = model.mirrorChromeStyle == .framed
            chromeBar.isFramedStyle = isFramed

            chromeBar.translatesAutoresizingMaskIntoConstraints = true
            chromeBar.autoresizingMask = isFramed ? [] : [.width, .height]
            chromeBar.alphaValue = 1
            chromeBar.chromeHeight = MirrorContentWindowController.toolbarBarHeight
            chromeBar.configure(
                deviceName: model.connectionWindowTitle,
                onHome: { model.sendAndroidKey("KEYCODE_HOME") },
                onRecentApps: { model.sendAndroidKey("KEYCODE_APP_SWITCH") },
                onPhoneFiles: {
                    NSApp.sendAction(#selector(AppDelegate.showPhoneFiles(_:)), to: nil, from: nil)
                },
                onScreenshot: { model.takeScreenshot() },
                onStopRecording: { model.toggleScreenRecording() }
            )
            chromeBar.configureAlwaysOnTop(
                isEnabled: model.mirrorAlwaysOnTopEnabled,
                onToggle: { [weak model] in
                    model?.toggleMirrorAlwaysOnTop()
                }
            )
            alwaysOnTopToolbarCancellable = model.$mirrorAlwaysOnTopEnabled
                .receive(on: RunLoop.main)
                .sink { [weak self] enabled in
                    self?.chromeBar.setAlwaysOnTopEnabled(enabled)
                    self?.applyAlwaysOnTop(enabled)
                }
            chromeBar.onClose = { [weak model] in model?.closePhoneWindow() }
            chromeBar.onMinimize = { [weak self, weak parent] in
                self?.windowWillMiniaturize()
                parent?.miniaturize(nil)
            }
            chromeBar.onZoom = { [weak parent] in parent?.zoom(nil) }
            chromeBar.onDragMouseDown = { [weak self] event in
                self?.dragWindowFromChrome(with: event)
            }
            chromeBar.onDragStateChange = { [weak self] isDragging in
                self?.setChromeDragging(isDragging)
            }
            chromeBar.onHoverChange = { [weak self] _ in
                self?.evaluateRevealZone()
            }
            setOnboardingChromeControlsVisible(false)
            chromeBar.setBarBackgroundVisible(true, animated: false)

            let toolbar = MirrorToolbarWindow(
                contentRect: NSRect(
                    x: 0,
                    y: 0,
                    width: toolbarWidth(for: parent),
                    height: MirrorContentWindowController.toolbarBarHeight
                ),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            toolbar.isReleasedWhenClosed = false
            toolbar.isOpaque = false
            toolbar.backgroundColor = .clear
            toolbar.hasShadow = true
            toolbar.level = .normal
            toolbar.ignoresMouseEvents = false
            if isFramed {
                let framedView = MirrorFramedChromeView(chromeBar: chromeBar)
                framedView.phoneCorners = .uniform(MirrorContentWindowController.onboardingCornerRadius())
                framedChromeView = framedView
                // The phone window's shadow stays the only shadow, hovered or not.
                toolbar.hasShadow = false
                toolbar.orderedBelowWindow = parent
                toolbar.contentView = framedView
                // Collapsed, the window still spans the phone plus padding;
                // it must not swallow clicks until it is revealed.
                toolbar.ignoresMouseEvents = true
            } else {
                toolbar.contentView = chromeBar
            }
            toolbar.alphaValue = 0
            parent.addChildWindow(toolbar, ordered: toolbarChildOrdering)
            toolbarWindow = toolbar
            chromeStyleCancellable = model.$mirrorChromeStyle
                .dropFirst()
                .removeDuplicates()
                .receive(on: RunLoop.main)
                .sink { [weak self, weak parent, weak model] _ in
                    guard let self, let parent, let model else { return }
                    self.uninstall()
                    self.install(parent: parent, model: model)
                }
            chromeBarVisibilityCancellable = model.$mirrorChromeBarVisibility
                .receive(on: RunLoop.main)
                .sink { [weak self] visibility in
                    self?.chromeBarVisibility = visibility
                    self?.applyChromeBarVisibility()
                }
            applyAlwaysOnTop(model.mirrorAlwaysOnTopEnabled)
            installWindowObservers(for: parent)
            repositionToolbarWindow()
            if !isMirroring {
                startRevealMonitoring()
                applyChromeBarVisibility()
            }
        }

        private func applyAlwaysOnTop(_ enabled: Bool) {
            let level: NSWindow.Level = enabled ? .floating : .normal
            parentWindow?.level = level
            toolbarWindow?.level = level
            if enabled && chromeVisible && !isMirroring {
                parentWindow?.orderFront(nil)
                toolbarWindow?.orderFront(nil)
            }
        }

        private func installWindowObservers(for parent: NSWindow) {
            removeWindowObservers()
            let center = NotificationCenter.default
            windowObservers.append(center.addObserver(
                forName: NSWindow.willMiniaturizeNotification,
                object: parent,
                queue: .main
            ) { [weak self] _ in
                guard let coordinator = self else { return }
                Task { @MainActor in
                    coordinator.windowWillMiniaturize()
                }
            })
            windowObservers.append(center.addObserver(
                forName: NSWindow.didDeminiaturizeNotification,
                object: parent,
                queue: .main
            ) { [weak self] _ in
                guard let coordinator = self else { return }
                Task { @MainActor in
                    coordinator.windowDidDeminiaturize()
                }
            })
        }

        private func removeWindowObservers() {
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers.removeAll()
        }

        private var toolbarChildOrdering: NSWindow.OrderingMode {
            framedChromeView == nil ? .above : .below
        }

        private func repositionToolbarWindow() {
            guard let parentWindow, let toolbarWindow else { return }
            let frame = parentWindow.frame
            if framedChromeView != nil {
                toolbarWindow.setFrame(MirrorFramedChromeView.windowFrame(around: frame), display: true)
                return
            }
            let toolbarWidth = toolbarWidth(for: parentWindow)
            var originY = frame.maxY + MirrorContentWindowController.toolbarGap
            if let visible = parentWindow.screen?.visibleFrame,
               originY + MirrorContentWindowController.toolbarBarHeight > visible.maxY {
                originY = frame.maxY - MirrorContentWindowController.toolbarBarHeight
            }
            toolbarWindow.setFrame(
                NSRect(
                    x: frame.midX - toolbarWidth / 2,
                    y: originY,
                    width: toolbarWidth,
                    height: MirrorContentWindowController.toolbarBarHeight
                ),
                display: true
            )
        }

        private func toolbarWidth(for window: NSWindow) -> CGFloat {
            let referenceWidth = onboardingReferenceHeight * onboardingPhoneAspect
            let contentSize = window.contentView?.bounds.size ?? window.frame.size
            let scale = max(
                0.1,
                min(contentSize.width / referenceWidth, contentSize.height / onboardingReferenceHeight)
            )
            return referenceWidth * scale
        }

        private func startRevealMonitoring() {
            guard revealMonitors.isEmpty else { return }
            if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] event in
                self?.evaluateRevealZone()
                return event
            }) {
                revealMonitors.append(local)
            }
            if let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] _ in
                self?.evaluateRevealZone()
            }) {
                revealMonitors.append(global)
            }
        }

        private func stopRevealMonitoring() {
            for monitor in revealMonitors {
                NSEvent.removeMonitor(monitor)
            }
            revealMonitors.removeAll()
        }

        private func revealZoneContains(_ point: NSPoint) -> Bool {
            guard let parentWindow, let toolbarWindow else { return false }
            if framedChromeView != nil {
                return MirrorFramedChromeView.revealZone(above: parentWindow.frame).contains(point)
            }
            let toolbarWidth = toolbarWidth(for: parentWindow)
            let phoneMinX = parentWindow.frame.midX - toolbarWidth / 2
            let zone = NSRect(
                x: phoneMinX,
                y: parentWindow.frame.maxY,
                width: toolbarWidth,
                height: MirrorContentWindowController.toolbarGap
                    + MirrorContentWindowController.toolbarBarHeight
                    + MirrorContentWindowController.toolbarRevealSlop
            )
            return zone.contains(point) || toolbarWindow.frame.contains(point)
        }

        private func evaluateRevealZone() {
            guard !isMirroring else {
                hideChromeImmediately()
                return
            }
            guard chromeBarVisibility == .onHover else {
                hideWorkItem?.cancel()
                isPointerInTopZone = false
                setChromeVisible(true)
                return
            }
            if revealZoneContains(NSEvent.mouseLocation) {
                isPointerInTopZone = true
                hideWorkItem?.cancel()
                setChromeVisible(true)
            } else {
                isPointerInTopZone = false
                scheduleHide()
            }
        }

        private func applyChromeBarVisibility() {
            guard !isMirroring else { return }
            if chromeBarVisibility == .always {
                hideWorkItem?.cancel()
                isPointerInTopZone = false
                setChromeVisible(true)
            } else {
                evaluateRevealZone()
            }
        }

        private func scheduleHide() {
            guard chromeBarVisibility == .onHover else {
                hideWorkItem?.cancel()
                setChromeVisible(true)
                return
            }
            guard !isDraggingChrome, !isPointerInTopZone else {
                isPointerInTopZone = true
                return
            }
            hideWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, !self.isDraggingChrome else { return }
                if self.isPointerInTopZone {
                    self.isPointerInTopZone = true
                    return
                }
                self.setChromeVisible(false)
            }
            hideWorkItem = workItem
            DispatchQueue.main.asyncAfter(
                deadline: .now() + MirrorContentWindowController.chromeHideDelay,
                execute: workItem
            )
        }

        private func setChromeVisible(_ visible: Bool) {
            guard !isMirroring || !visible else { return }
            guard chromeVisible != visible else { return }
            chromeVisible = visible
            guard let toolbarWindow else { return }

            if let framedView = framedChromeView {
                setFramedChromeVisible(visible, toolbar: toolbarWindow, framedView: framedView)
                return
            }

            if visible {
                repositionToolbarWindow()
                setOnboardingChromeControlsVisible(true)
                toolbarWindow.ignoresMouseEvents = false
                parentWindow?.orderFront(nil)
                toolbarWindow.orderFront(nil)
            } else {
                toolbarWindow.ignoresMouseEvents = true
            }

            guard !Logger.isRunningUnderXCTest else {
                toolbarWindow.alphaValue = visible ? 1 : 0
                if !chromeVisible {
                    setOnboardingChromeControlsVisible(false)
                }
                return
            }

            NSAnimationContext.runAnimationGroup { context in
                context.duration = visible ? MirrorChromeBar.barRevealDuration : MirrorChromeBar.barHideDuration
                context.timingFunction = CAMediaTimingFunction(name: visible ? .easeOut : .easeInEaseOut)
                toolbarWindow.animator().alphaValue = visible ? 1 : 0
            } completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if !self.chromeVisible {
                        self.setOnboardingChromeControlsVisible(false)
                    }
                }
            }
        }

        /// Framed style: the window stays opaque while the frame grows out
        /// from behind the phone (or shrinks back), then goes transparent.
        private func setFramedChromeVisible(
            _ visible: Bool,
            toolbar: NSWindow,
            framedView: MirrorFramedChromeView
        ) {
            if visible {
                repositionToolbarWindow()
                setOnboardingChromeControlsVisible(true)
                toolbar.alphaValue = 1
                toolbar.ignoresMouseEvents = false
                parentWindow?.orderFront(nil)
                toolbar.orderFront(nil)
            } else {
                toolbar.ignoresMouseEvents = true
            }
            framedView.setExpanded(visible, animated: !Logger.isRunningUnderXCTest) { [weak self] in
                Task { @MainActor in
                    guard let self, !self.chromeVisible else { return }
                    self.toolbarWindow?.alphaValue = 0
                    self.setOnboardingChromeControlsVisible(false)
                }
            }
        }

        private func hideChromeImmediately() {
            hideWorkItem?.cancel()
            framedChromeView?.setExpanded(false, animated: false)
            chromeVisible = false
            isPointerInTopZone = false
            toolbarWindow?.alphaValue = 0
            toolbarWindow?.ignoresMouseEvents = true
            setOnboardingChromeControlsVisible(false)
        }

        private func windowWillMiniaturize() {
            hideChromeImmediately()
            stopRevealMonitoring()
            if let parentWindow, let toolbarWindow {
                parentWindow.removeChildWindow(toolbarWindow)
                toolbarWindow.orderOut(nil)
            }
        }

        private func windowDidDeminiaturize() {
            guard let parentWindow, let toolbarWindow else { return }
            parentWindow.addChildWindow(toolbarWindow, ordered: toolbarChildOrdering)
            repositionToolbarWindow()
            toolbarWindow.ignoresMouseEvents = true
            if !isMirroring {
                startRevealMonitoring()
            }
            parentWindow.makeKeyAndOrderFront(nil)
        }

        private func setOnboardingChromeControlsVisible(_ visible: Bool) {
            chromeBar.setControlsVisible(visible)
            chromeBar.setTrailingActionsMode(visible ? .alwaysOnTopOnly : .hidden)
        }

        private func setChromeDragging(_ isDragging: Bool) {
            isDraggingChrome = isDragging
            if isDragging {
                hideWorkItem?.cancel()
                setChromeVisible(true)
            } else {
                evaluateRevealZone()
            }
        }

        private func dragWindowFromChrome(with event: NSEvent) {
            guard let parentWindow else { return }
            setChromeDragging(true)
            defer { setChromeDragging(false) }

            // The mouse-down originates in the detached toolbar window, so
            // NSWindow.performDrag can fail to move the parent connection
            // window. Track the drag explicitly and keep the toolbar aligned.
            let startMouse = NSEvent.mouseLocation
            let startOrigin = parentWindow.frame.origin
            trackingLoop: while true {
                guard let next = NSApp.nextEvent(
                    matching: [.leftMouseDragged, .leftMouseUp],
                    until: .distantFuture,
                    inMode: .eventTracking,
                    dequeue: true
                ) else { continue }

                switch next.type {
                case .leftMouseUp:
                    break trackingLoop
                default:
                    let current = NSEvent.mouseLocation
                    parentWindow.setFrameOrigin(NSPoint(
                        x: startOrigin.x + (current.x - startMouse.x),
                        y: startOrigin.y + (current.y - startMouse.y)
                    ))
                    repositionToolbarWindow()
                }
            }
        }
    }
}
