import AppKit
import Network
import XCTest
@testable import PhoneRelay

final class MirrorInputTests: XCTestCase {
    private func key(
        _ characters: String, code: UInt16 = 0, flags: NSEvent.ModifierFlags = [],
        type: NSEvent.EventType = .keyDown, plain: String? = nil, repeats: Bool = false
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, characters: characters, charactersIgnoringModifiers: plain ?? characters,
            isARepeat: repeats, keyCode: code
        ))
    }

    // MARK: - Typing

    func testCapsLockOptionKeypadAndHeldKeysAllType() throws {
        XCTAssertEqual(MirrorSession.phoneText(for: try key("a")), "a")
        XCTAssertEqual(MirrorSession.phoneText(for: try key("A", flags: .shift)), "A")
        XCTAssertEqual(MirrorSession.phoneText(for: try key("A", flags: .capsLock)), "A")
        // Option-L on a German keyboard.
        XCTAssertEqual(MirrorSession.phoneText(for: try key("@", code: 37, flags: .option, plain: "l")), "@")
        XCTAssertEqual(MirrorSession.phoneText(for: try key("4", code: 0x56, flags: .numericPad)), "4")
        XCTAssertEqual(MirrorSession.phoneText(for: try key("e", repeats: true)), "e")
    }

    func testShortcutsAndNonTextKeysDoNotType() throws {
        XCTAssertNil(MirrorSession.phoneText(for: try key("q", flags: .command)))
        XCTAssertNil(MirrorSession.phoneText(for: try key("\u{01}", flags: .control, plain: "a")))
        XCTAssertNil(MirrorSession.phoneText(for: try key("π", flags: [.command, .option], plain: "p")))
        XCTAssertNil(MirrorSession.phoneText(for: try key("\u{F704}", code: 0x7A, flags: .function)))
        XCTAssertNil(MirrorSession.phoneText(for: try key("\u{F739}", code: 0x47, flags: .numericPad)))
        XCTAssertNil(MirrorSession.phoneText(for: try key("a", type: .keyUp)))
        // The first press of a dead key has no character yet.
        XCTAssertNil(MirrorSession.phoneText(for: try key("", flags: .option, plain: "e")))
    }

    @MainActor
    func testCommandShortcutsStillWorkWithCapsLockOn() throws {
        let copy = try key("c", code: 8, flags: [.command, .capsLock])
        XCTAssertEqual(MirrorSession.androidCommandShortcutKey(for: copy), .c)
        XCTAssertTrue(MirrorSession.isMirrorCommandShortcut(try key("l", flags: [.command, .capsLock])))
        XCTAssertNil(MirrorSession.androidCommandShortcutKey(for: try key("c", flags: [.command, .shift])))

        let view = MirrorRenderView()
        var forwarded = 0
        view.onKeyEvent = { _ in forwarded += 1 }
        XCTAssertTrue(view.performKeyEquivalent(with: copy))
        XCTAssertEqual(forwarded, 1)
    }

    // MARK: - Right-click

    @MainActor
    func testRightClickOnThePhoneGoesBackUnlessLocked() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 400),
            styleMask: .borderless, backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        let view = MirrorRenderView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        window.contentView = view
        view.setStreamSize(width: 1000, height: 2000)
        var backs = 0
        view.onBack = { backs += 1 }
        view.onPointerEvent = { _ in XCTFail("A right-click must not also tap") }
        func rightClick(x: CGFloat, y: CGFloat) throws {
            view.rightMouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
        try rightClick(x: 100, y: 200)
        XCTAssertEqual(backs, 1)
        try rightClick(x: 500, y: 200)
        XCTAssertEqual(backs, 1, "outside the picture")
        view.setDeviceLocked(true)
        try rightClick(x: 100, y: 200)
        XCTAssertEqual(backs, 1, "locked phone")
    }

    // MARK: - Drops

    private func withPasteboard(_ body: (NSPasteboard) throws -> Void) rethrows {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        try body(pasteboard)
    }

    func testDropReadsLinksTextAndFiles() throws {
        let page = try XCTUnwrap(URL(string: "https://example.com/recipes?a=1&b=2"))
        withPasteboard {
            $0.writeObjects([page as NSURL])
            XCTAssertEqual(MirrorDrop(pasteboard: $0), .link(page))
        }
        withPasteboard {
            $0.setString(" https://example.com/recipes?a=1&b=2\n", forType: .string)
            XCTAssertEqual(MirrorDrop(pasteboard: $0), .link(page))
        }
        for text in ["see https://example.com now", "intent://x#Intent;end", "file:///etc/hosts", "tel:123", "https://"] {
            withPasteboard {
                $0.setString(text, forType: .string)
                XCTAssertEqual(MirrorDrop(pasteboard: $0), .text(text))
            }
        }
        withPasteboard {
            let file = URL(fileURLWithPath: "/tmp/a.txt")
            $0.writeObjects([file as NSURL])
            XCTAssertEqual(MirrorDrop(pasteboard: $0), .files([file]))
        }
        withPasteboard {
            $0.setString("  \n", forType: .string)
            XCTAssertNil(MirrorDrop(pasteboard: $0))
        }
    }

    func testLinkCommandCannotBreakOutOfItsQuotes() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/a'b?x=1&y=$(reboot);z"))
        let command = AppModel.openLinkCommand(for: url)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "am() { for a in \"$@\"; do echo \"$a\"; done; }; " + command]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.last, url.absoluteString)
        XCTAssertEqual(lines.count, 7)
        XCTAssertTrue(AppModel.reportsActivityError("Starting: Intent\nError: Activity not started"))
        XCTAssertFalse(AppModel.reportsActivityError("Starting: Intent { dat=https://example.com/Error }"))
    }

    // MARK: - Private clipboard

    @MainActor
    func testPasswordsStayOnTheMacUntilPasted() async throws {
        let phone = try await FakeControlSocket.start()
        defer { phone.stop() }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        func copy(_ text: String, marker: String? = nil) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            if let marker { pasteboard.setString("", forType: NSPasteboard.PasteboardType(marker)) }
        }
        copy("old-secret", marker: "org.nspasteboard.ConcealedType")
        let bridge = ClipboardBridge(channel: phone.channel, pasteboard: pasteboard)
        var skipped = 0
        bridge.onPrivateItemSkipped = { skipped += 1 }
        bridge.start()
        bridge.stop()
        XCTAssertEqual(skipped, 0, "an item copied before the session needs no notice")

        copy("hunter2", marker: "org.nspasteboard.ConcealedType")
        bridge.pollHostClipboard()
        bridge.pollHostClipboard()
        XCTAssertEqual(skipped, 1, "one notice per copy")
        copy("hunter3", marker: "com.agilebits.onepassword")
        bridge.pollHostClipboard()
        XCTAssertEqual(skipped, 2)

        copy("shopping list")
        bridge.pollHostClipboard()
        copy("pasted-secret", marker: "org.nspasteboard.ConcealedType")
        bridge.pasteToDevice()
        copy("pässwort", marker: "org.nspasteboard.ConcealedType")
        bridge.pasteToDevice()

        let expected = ScrcpyControlChannel.setClipboardMessage(text: "shopping list", paste: false, sequence: 0)
            + ScrcpyControlChannel.textMessage(for: "pasted-secret")
            + ScrcpyControlChannel.setClipboardMessage(text: "pässwort", paste: true, sequence: 0)
        let received = try await phone.bytes(count: expected.count)
        XCTAssertEqual(received, expected)
    }
}

/// The phone's end of a scrcpy control connection, on this Mac.
private final class FakeControlSocket: @unchecked Sendable {
    let channel: ScrcpyControlChannel
    private let listener: NWListener
    private let lock = NSLock()
    private var received = Data()

    private init(listener: NWListener, channel: ScrcpyControlChannel) {
        self.listener = listener
        self.channel = channel
    }

    @MainActor
    static func start() async throws -> FakeControlSocket {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let accepted = Box()
        listener.newConnectionHandler = { connection in
            accepted.connection = connection
            connection.start(queue: .global())
            accepted.read()
        }
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: .global())
        }
        let port = try XCTUnwrap(listener.port)
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        connection.start(queue: .global())
        let socket = FakeControlSocket(
            listener: listener,
            channel: ScrcpyControlChannel(connection: connection, startConnection: false) { _ in }
        )
        accepted.owner = socket
        return socket
    }

    func stop() { listener.cancel() }

    func bytes(count: Int) async throws -> Data {
        for _ in 0..<200 {
            if snapshot().count >= count { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // A short wait catches anything extra that should not have been sent.
        try await Task.sleep(nanoseconds: 100_000_000)
        return snapshot()
    }

    private func snapshot() -> Data { lock.withLock { received } }
    fileprivate func append(_ data: Data) { lock.withLock { received.append(data) } }

    private final class Box: @unchecked Sendable {
        var connection: NWConnection?
        var owner: FakeControlSocket?
        private var early = Data()

        func read() {
            connection?.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, done, error in
                if let data {
                    early.append(data)
                    if let owner { owner.append(early); early = Data() }
                }
                if !done, error == nil { read() }
            }
        }
    }
}
