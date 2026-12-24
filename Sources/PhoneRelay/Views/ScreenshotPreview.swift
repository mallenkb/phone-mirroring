import AppKit

/// The thumbnail that appears beside the phone after a screenshot. Drag it
/// into another app, open it, or delete it. It leaves by itself.
@MainActor
final class ScreenshotPreviewController {
    static let shared = ScreenshotPreviewController()
    static let visibleSeconds: TimeInterval = 8

    private var panel: NSPanel?
    private var dismissal: Task<Void, Never>?

    func show(
        url: URL, title: String, beside window: NSWindow?, onDelete: @escaping () -> Void
    ) {
        // Unit tests take screenshots too; only the running app shows panels.
        guard NSApp?.isRunning == true, let image = NSImage(contentsOf: url) else { return }
        dismiss()
        let card = ScreenshotPreviewCard(url: url, image: image, title: title)
        card.onOpen = { [weak self] in
            NSWorkspace.shared.open(url)
            self?.dismiss()
        }
        card.onDelete = { [weak self] in
            self?.dismiss()
            onDelete()
        }
        card.onDragged = { [weak self] in self?.dismiss() }
        card.onHoldChange = { [weak self] held in
            held ? self?.dismissal?.cancel() : self?.scheduleDismissal()
        }
        let visibleWindow = window.flatMap { $0.isVisible && !NSApp.isHidden ? $0 : nil }
        let screen = visibleWindow?.screen ?? NSScreen.main
        let size = card.fittingSize
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        // Still appears for a screenshot taken while the phone is hidden.
        panel.canHide = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = card
        panel.setFrameOrigin(Self.origin(
            size: size, beside: visibleWindow?.frame, in: screen?.visibleFrame ?? .zero
        ))
        panel.orderFrontRegardless()
        self.panel = panel
        scheduleDismissal()
    }

    func dismiss() {
        dismissal?.cancel()
        dismissal = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private func scheduleDismissal() {
        dismissal?.cancel()
        dismissal = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.visibleSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    /// Right of the phone, or left when there's no room, level with its lower
    /// edge. Without a phone on screen: the bottom right corner.
    nonisolated static func origin(size: NSSize, beside phone: NSRect?, in visible: NSRect) -> NSPoint {
        let gap: CGFloat = 20
        let corner = NSPoint(x: visible.maxX - size.width - gap, y: visible.minY + gap)
        guard let phone else { return corner }
        let y = min(max(phone.minY + gap, visible.minY + gap), max(visible.minY, visible.maxY - size.height - gap))
        if phone.maxX + gap + size.width <= visible.maxX { return NSPoint(x: phone.maxX + gap, y: y) }
        if phone.minX - gap - size.width >= visible.minX {
            return NSPoint(x: phone.minX - gap - size.width, y: y)
        }
        return corner
    }
}

final class ScreenshotPreviewCard: NSView {
    var onOpen: (() -> Void)?
    var onDelete: (() -> Void)?
    var onDragged: (() -> Void)?
    /// True while the pointer is over the card or dragging from it.
    var onHoldChange: ((Bool) -> Void)?

    init(url: URL, image: NSImage, title: String) {
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.17, alpha: 1).cgColor
        layer?.cornerRadius = 14
        layer?.setValue("continuous", forKey: "cornerCurve")

        let thumbnail = ScreenshotDragView(url: url, image: image)
        thumbnail.onClick = { [weak self] in self?.onOpen?() }
        thumbnail.onDragStart = { [weak self] in self?.onHoldChange?(true) }
        thumbnail.onDragEnd = { [weak self] wasDropped in
            wasDropped ? self?.onDragged?() : self?.onHoldChange?(false)
        }
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .white

        let open = NSButton(title: "Open", target: self, action: #selector(openPressed))
        let delete = NSButton(title: "Delete", target: self, action: #selector(deletePressed))
        delete.toolTip = "Move this screenshot to the Trash"
        let buttons = NSStackView(views: [open, delete])
        buttons.distribution = .fillEqually
        buttons.spacing = 8

        let stack = NSStackView(views: [thumbnail, titleLabel, buttons])
        stack.orientation = .vertical
        stack.spacing = 11
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        let fitted = Self.thumbnailSize(for: image.size)
        NSLayoutConstraint.activate([
            thumbnail.widthAnchor.constraint(equalToConstant: fitted.width),
            thumbnail.heightAnchor.constraint(equalToConstant: fitted.height),
            buttons.widthAnchor.constraint(equalToConstant: 160),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14)
        ])
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self
        ))
    }

    required init?(coder: NSCoder) { nil }

    static func thumbnailSize(for image: NSSize) -> NSSize {
        guard image.width > 0, image.height > 0 else { return NSSize(width: 100, height: 200) }
        let scale = min(160 / image.width, 210 / image.height)
        return NSSize(width: (image.width * scale).rounded(), height: (image.height * scale).rounded())
    }

    override func mouseEntered(with event: NSEvent) { onHoldChange?(true) }
    override func mouseExited(with event: NSEvent) {
        // A drag leaves the card too, and must not start the countdown.
        if NSEvent.pressedMouseButtons == 0 { onHoldChange?(false) }
    }

    @objc private func openPressed() { onOpen?() }
    @objc private func deletePressed() { onDelete?() }
}

/// The picture itself. Dragging it carries the saved file.
private final class ScreenshotDragView: NSView, NSDraggingSource {
    var onClick: (() -> Void)?
    var onDragStart: (() -> Void)?
    var onDragEnd: ((Bool) -> Void)?
    private let url: URL
    private let image: NSImage
    private var mouseDownPoint: NSPoint?

    init(url: URL, image: NSImage) {
        self.url = url
        self.image = image
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.3).cgColor
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Screenshot. Drag it into another app.")
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) { image.draw(in: bounds) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { mouseDownPoint = event.locationInWindow }

    override func mouseUp(with event: NSEvent) {
        if mouseDownPoint != nil { onClick?() }
        mouseDownPoint = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint,
              hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 3 else { return }
        mouseDownPoint = nil
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(bounds, contents: image)
        onDragStart?()
        beginDraggingSession(with: [item], event: event, source: self)
    }

    /// Copy only: the screenshot stays in its folder wherever it's dropped.
    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation { .copy }

    func draggingSession(
        _ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation
    ) { onDragEnd?(!operation.isEmpty) }
}
