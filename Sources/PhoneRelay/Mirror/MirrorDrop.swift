import AppKit

/// What a drag onto the mirror holds, and so what dropping it does.
enum MirrorDrop: Equatable {
    case files([URL])
    case link(URL)
    case text(String)

    static let pasteboardTypes: [NSPasteboard.PasteboardType] = [.fileURL, .URL, .string]

    init?(pasteboard: NSPasteboard) {
        let files = pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        if !files.isEmpty {
            self = .files(files)
            return
        }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        if let link = urls.first(where: Self.isWebLink) {
            self = .link(link)
            return
        }
        guard let text = pasteboard.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if let link = Self.webLink(in: text) {
            self = .link(link)
        } else {
            self = .text(text)
        }
    }

    /// Only web pages open on the phone. Other schemes can start any app
    /// there, so they are treated as text.
    private static func isWebLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "https" || scheme == "http") && url.host?.isEmpty == false
    }

    /// A link dragged from an app that only offers it as text.
    private static func webLink(in text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: \.isWhitespace),
              let url = URL(string: trimmed), isWebLink(url) else { return nil }
        return url
    }
}

/// Covers the phone's screen while a link or text is held over it.
final class MirrorDropOverlayView: NSView {
    private let outline = CAShapeLayer()
    private let cornerRadius: CGFloat
    private static let accent = NSColor(srgbRed: 0.40, green: 0.91, blue: 0.98, alpha: 1)

    /// Nil for files, which keep their own progress notice.
    init?(drop: MirrorDrop, cornerRadius: CGFloat) {
        let symbol: String
        let title: String
        let detail: String
        switch drop {
        case .files:
            return nil
        case .link(let url):
            symbol = "link"
            title = "Open on phone"
            detail = url.host ?? url.absoluteString
        case .text(let text):
            symbol = "text.cursor"
            title = "Add to the field you’re in"
            detail = text.trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: .newlines).first ?? ""
        }
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.03, green: 0.16, blue: 0.20, alpha: 0.94).cgColor
        outline.fillColor = nil
        outline.strokeColor = Self.accent.cgColor
        outline.lineWidth = 2
        outline.lineDashPattern = [6, 4]
        layer?.addSublayer(outline)

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 32, weight: .medium)
        icon.contentTintColor = Self.accent
        let titleLabel = Self.label(title, font: .systemFont(ofSize: 19, weight: .semibold), color: .white)
        let detailLabel = Self.label(
            detail, font: .systemFont(ofSize: 14), color: NSColor.white.withAlphaComponent(0.78)
        )
        let stack = NSStackView(views: [icon, titleLabel, detailLabel])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24)
        ])
    }

    required init?(coder: NSCoder) { nil }

    /// The drag stays with the render view underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let inset = bounds.insetBy(dx: 10, dy: 10)
        let radius = max(0, min(cornerRadius - 10, min(inset.width, inset.height) / 2))
        outline.frame = bounds
        outline.path = CGPath(
            roundedRect: inset, cornerWidth: radius, cornerHeight: radius, transform: nil
        )
    }

    private static func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.alignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }
}
