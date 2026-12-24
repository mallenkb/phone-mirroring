import AppKit

/// The menu behind the menu bar icon: see the connection, capture or
/// disconnect without finding the window. Rebuilt every time it opens.
@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    struct State: Equatable {
        /// Nil until a phone has been set up.
        var phoneName: String?
        var connection: String
        var isPhoneOnScreen: Bool
        var isMirroring: Bool
        var isRecording: Bool
        var opensAtLogin: Bool
        /// False when another app owns ⌥⌘P.
        var hasGlobalShortcut: Bool
    }

    struct Actions {
        var togglePhone: () -> Void
        var takeScreenshot: () -> Void
        var toggleRecording: () -> Void
        var showPhoneFiles: () -> Void
        var toggleOpenAtLogin: () -> Void
        var showSettings: () -> Void
        var disconnect: () -> Void
        var quit: () -> Void
    }

    let menu = NSMenu()
    private let state: () -> State
    private let actions: Actions

    init(state: @escaping () -> State, actions: Actions) {
        self.state = state
        self.actions = actions
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        rebuild()
    }

    func menuNeedsUpdate(_ menu: NSMenu) { rebuild() }

    private func rebuild() {
        let state = state()
        menu.removeAllItems()
        menu.addItem(header(state))
        menu.addItem(.separator())
        add(state.isPhoneOnScreen ? "Hide Phone" : "Show Phone", symbol: "iphone.gen3",
            key: state.hasGlobalShortcut ? "p" : "", modifiers: [.option, .command],
            action: #selector(togglePhone))
        menu.addItem(.separator())
        add("Take Screenshot", symbol: "camera", key: "s", modifiers: [.shift, .command],
            isEnabled: state.isMirroring, action: #selector(takeScreenshot))
        add(state.isRecording ? "Stop Recording" : "Start Recording",
            symbol: state.isRecording ? "stop.circle" : "record.circle",
            key: "r", modifiers: [.shift, .command],
            isEnabled: state.isMirroring || state.isRecording, action: #selector(toggleRecording))
        add("Phone Files", symbol: "folder", key: "f", modifiers: [.shift, .command],
            action: #selector(showPhoneFiles))
        menu.addItem(.separator())
        add("Open at Login", action: #selector(toggleOpenAtLogin))
            .state = state.opensAtLogin ? .on : .off
        add("Settings…", key: ",", action: #selector(showSettings))
        menu.addItem(.separator())
        add("Disconnect", isEnabled: state.isMirroring, action: #selector(disconnect))
        add("Quit Phone Relay", key: "q", action: #selector(quit))
    }

    private func header(_ state: State) -> NSMenuItem {
        let item = NSMenuItem(title: state.phoneName ?? state.connection, action: nil, keyEquivalent: "")
        item.isEnabled = false
        guard let phoneName = state.phoneName else { return item }
        let title = NSMutableAttributedString(
            string: phoneName,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ]
        )
        title.append(NSAttributedString(
            string: "\n" + state.connection,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        ))
        item.attributedTitle = title
        return item
    }

    @discardableResult
    private func add(
        _ title: String,
        symbol: String? = nil,
        key: String = "",
        modifiers: NSEvent.ModifierFlags = .command,
        isEnabled: Bool = true,
        action: Selector
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        item.isEnabled = isEnabled
        if let symbol {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        menu.addItem(item)
        return item
    }

    @objc private func togglePhone() { actions.togglePhone() }
    @objc private func takeScreenshot() { actions.takeScreenshot() }
    @objc private func toggleRecording() { actions.toggleRecording() }
    @objc private func showPhoneFiles() { actions.showPhoneFiles() }
    @objc private func toggleOpenAtLogin() { actions.toggleOpenAtLogin() }
    @objc private func showSettings() { actions.showSettings() }
    @objc private func disconnect() { actions.disconnect() }
    @objc private func quit() { actions.quit() }
}

extension AppModel {
    /// "Connected over Wi-Fi", or what the connection window would say.
    var statusMenuConnectionText: String {
        guard hasActiveMirrorSession else { return connectionPillState.text }
        if isMirroringUnencrypted { return "Connected over Wi-Fi, not encrypted" }
        return Self.isWirelessTransport(
            serial: selectedDevice.adbSerial, network: selectedDevice.network
        ) ? "Connected over Wi-Fi" : "Connected by USB"
    }

    func toggleOpenAtLogin() {
        do {
            try LoginItem.toggle()
        } catch {
            Logger.log("Open at Login change failed: \(error.localizedDescription)")
            reportError("Couldn’t change Open at Login", "Open System Settings › General › Login Items and change it there.")
        }
    }
}
