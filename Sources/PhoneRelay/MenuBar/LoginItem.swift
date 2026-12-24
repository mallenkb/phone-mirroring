import AppKit
import Carbon
import ServiceManagement

/// "Open at Login", backed by the system's own list in System Settings.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func toggle() throws {
        switch SMAppService.mainApp.status {
        case .enabled:
            try SMAppService.mainApp.unregister()
        case .requiresApproval:
            // Turned off in System Settings; only the user can turn it back on.
            SMAppService.openSystemSettingsLoginItems()
        default:
            try SMAppService.mainApp.register()
        }
    }

    /// Whether macOS opened the app at login. Only valid while the app is
    /// finishing its launch.
    static var launchedThisProcess: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEOpenApplication) else { return false }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
            == OSType(keyAELaunchedAsLogInItem)
    }
}
