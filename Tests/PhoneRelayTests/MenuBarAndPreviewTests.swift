import AppKit
import XCTest
@testable import PhoneRelay

final class MenuBarAndPreviewTests: XCTestCase {
    @MainActor
    private func controller(
        _ state: @escaping () -> StatusMenuController.State, log: @escaping (String) -> Void = { _ in }
    ) -> StatusMenuController {
        StatusMenuController(state: state, actions: .init(
            togglePhone: { log("phone") }, takeScreenshot: { log("shot") },
            toggleRecording: { log("record") }, showPhoneFiles: { log("files") },
            toggleOpenAtLogin: { log("login") }, showSettings: { log("settings") },
            disconnect: { log("disconnect") }, quit: { log("quit") }
        ))
    }

    private let mirroring = StatusMenuController.State(
        phoneName: "Galaxy S22+", connection: "Connected over Wi-Fi", isPhoneOnScreen: true,
        isMirroring: true, isRecording: false, opensAtLogin: true, hasGlobalShortcut: true
    )

    @MainActor
    func testMenuFollowsThePhone() {
        var state = mirroring
        let controller = controller({ state })
        func titles() -> [String] {
            controller.menuNeedsUpdate(controller.menu)
            return controller.menu.items.filter { !$0.isSeparatorItem }
                .map { $0.attributedTitle?.string ?? $0.title }
        }
        func item(_ title: String) -> NSMenuItem? { controller.menu.item(withTitle: title) }
        XCTAssertEqual(titles(), [
            "Galaxy S22+\nConnected over Wi-Fi", "Hide Phone", "Take Screenshot", "Start Recording",
            "Phone Files", "Open at Login", "Settings…", "Disconnect", "Quit Phone Relay"
        ])
        XCTAssertEqual(item("Hide Phone")?.keyEquivalent, "p")
        XCTAssertEqual(item("Hide Phone")?.keyEquivalentModifierMask, [.option, .command])
        XCTAssertEqual(item("Open at Login")?.state, .on)

        state = StatusMenuController.State(
            phoneName: nil, connection: "No phone connected", isPhoneOnScreen: false,
            isMirroring: false, isRecording: false, opensAtLogin: false, hasGlobalShortcut: false
        )
        XCTAssertEqual(Array(titles().prefix(2)), ["No phone connected", "Show Phone"])
        XCTAssertEqual(item("Show Phone")?.keyEquivalent, "", "never advertise a shortcut that won't work")
        for title in ["Take Screenshot", "Start Recording", "Disconnect"] {
            XCTAssertEqual(item(title)?.isEnabled, false, title)
        }
        state.isRecording = true
        _ = titles()
        XCTAssertEqual(item("Stop Recording")?.isEnabled, true)
    }

    @MainActor
    func testEachItemRunsItsOwnAction() {
        _ = NSApplication.shared // menu items are sent through the app
        var log: [String] = []
        let controller = controller({ [mirroring] in mirroring }, log: { log.append($0) })
        for (index, item) in controller.menu.items.enumerated() where item.action != nil {
            controller.menu.performActionForItem(at: index)
        }
        XCTAssertEqual(log, ["phone", "shot", "record", "files", "login", "settings", "disconnect", "quit"])
    }

    func testPreviewSitsBesideThePhoneAndStaysOnScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let size = NSSize(width: 188, height: 310)
        func origin(_ phone: NSRect?) -> NSPoint {
            ScreenshotPreviewController.origin(size: size, beside: phone, in: screen)
        }
        XCTAssertEqual(origin(NSRect(x: 100, y: 100, width: 350, height: 700)), NSPoint(x: 470, y: 120))
        XCTAssertEqual(origin(NSRect(x: 1080, y: 100, width: 350, height: 700)), NSPoint(x: 872, y: 120))
        XCTAssertEqual(origin(nil), NSPoint(x: 1232, y: 20))
        for phone in [NSRect(x: 0, y: -300, width: 1440, height: 875), NSRect(x: 100, y: 800, width: 350, height: 700)] {
            XCTAssertTrue(screen.contains(NSRect(origin: origin(phone), size: size)), "\(phone)")
        }
    }

    func testThumbnailKeepsThePhonesShape() {
        let tall = ScreenshotPreviewCard.thumbnailSize(for: NSSize(width: 1080, height: 2340))
        XCTAssertEqual(tall, NSSize(width: 97, height: 210))
        let wide = ScreenshotPreviewCard.thumbnailSize(for: NSSize(width: 2340, height: 1080))
        XCTAssertEqual(wide, NSSize(width: 160, height: 74))
    }
}
