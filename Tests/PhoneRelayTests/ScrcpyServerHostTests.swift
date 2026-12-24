import XCTest
@testable import PhoneRelay

final class ScrcpyServerHostTests: XCTestCase {
    func testAndroidDisplayRefreshRateParserFindsSupportedModesAndAlternatives() {
        let output = """
        DisplayDeviceInfo{"Built-in Screen": uniqueId="local:4630947232163847826", 1080 x 2340, modeId 1, defaultModeId 1, supportedModes [{id=1, width=1080, height=2340, fps=60.000004, alternativeRefreshRates=[120.00001]}, {id=2, width=1080, height=2340, fps=120.00001, alternativeRefreshRates=[60.000004]}]}
        DisplayModeDirector
          peakRefreshRate=120.0
        """

        XCTAssertEqual(MirrorSession.androidDisplayRefreshRates(in: output), [60, 120])
    }

    func testAutomaticMirrorMaxFpsCapsPhoneRateToMacDisplayRate() {
        XCTAssertEqual(
            MirrorSession.automaticMirrorMaxFps(
                androidRefreshRates: [60, 120],
                macRefreshRate: 60
            ),
            60
        )
        XCTAssertEqual(
            MirrorSession.automaticMirrorMaxFps(
                androidRefreshRates: [60, 120],
                macRefreshRate: 120
            ),
            120
        )
    }

    func testAutomaticMirrorMaxFpsCapsMacRateToPhoneMaximum() {
        XCTAssertEqual(
            MirrorSession.automaticMirrorMaxFps(
                androidRefreshRates: [60, 90],
                macRefreshRate: 120
            ),
            90
        )
    }

    func testAutomaticMirrorMaxFpsUsesPhoneMaxWhenMacRefreshIsUnknown() {
        XCTAssertEqual(
            MirrorSession.automaticMirrorMaxFps(
                androidRefreshRates: [60, 90, 120],
                macRefreshRate: nil
            ),
            120
        )
    }

    func testScreenOffDeadlineMovesForwardAfterActivity() {
        let firstActivity = Date(timeIntervalSince1970: 100)
        let laterActivity = Date(timeIntervalSince1970: 125)

        XCTAssertEqual(
            MirrorSession.screenOffDeadline(after: firstActivity, delay: 30),
            Date(timeIntervalSince1970: 130)
        )
        XCTAssertEqual(
            MirrorSession.screenOffDeadline(after: laterActivity, delay: 30),
            Date(timeIntervalSince1970: 155)
        )
    }

    func testScreenOffOnlyFiresAfterIdleDeadline() {
        let deadline = Date(timeIntervalSince1970: 130)

        XCTAssertFalse(MirrorSession.shouldTurnScreenOff(now: Date(timeIntervalSince1970: 129.9), deadline: deadline))
        XCTAssertTrue(MirrorSession.shouldTurnScreenOff(now: Date(timeIntervalSince1970: 130), deadline: deadline))
        XCTAssertTrue(MirrorSession.shouldTurnScreenOff(now: Date(timeIntervalSince1970: 131), deadline: deadline))
    }

    func testManualScreenPowerShortcutUsesScrcpyDisplayOffMessage() {
        XCTAssertEqual(
            Array(ScrcpyControlChannel.displayPowerMessage(.off)),
            [10, 0]
        )
    }

    func testDefaultServerArgumentsDisableAudioForStableNativeMirrorStartup() {
        let arguments = ScrcpyServerHost.serverArguments(for: .init(
            scid: 0x1234ABCD,
            localPort: 37283
        ))

        XCTAssertTrue(arguments.contains("audio=false"))
        XCTAssertFalse(arguments.contains("audio=true"))
        XCTAssertFalse(arguments.contains("audio_codec=raw"))
        XCTAssertFalse(arguments.contains("audio_source=output"))
        XCTAssertFalse(arguments.contains("audio_source=playback"))
        XCTAssertFalse(arguments.contains("audio_dup=true"))
    }

    func testWirelessMirrorServerArgumentsDisableAudioForStableNativeMirrorStartup() {
        let options = ScrcpyServerHost.Options(
            scid: 0x1234ABCD,
            localPort: 37283,
            serial: "192.0.2.24:40719"
        )

        let arguments = ScrcpyServerHost.serverArguments(for: options)

        XCTAssertTrue(arguments.contains("audio=false"))
        XCTAssertFalse(arguments.contains("audio=true"))
        XCTAssertFalse(arguments.contains("audio_codec=raw"))
        XCTAssertFalse(arguments.contains("audio_source=output"))
        XCTAssertFalse(arguments.contains("audio_source=playback"))
        XCTAssertFalse(arguments.contains("audio_dup=true"))
    }

    func testServerArgumentsEnableAudioWithUpstreamDefaultsWhenOptedIn() {
        // Match upstream scrcpy defaults by enabling audio without forcing
        // codec/source/bit-rate options that can crash some Samsung builds.
        let arguments = ScrcpyServerHost.serverArguments(for: .init(
            scid: 0x1234ABCD,
            localPort: 37283,
            audio: true
        ))

        XCTAssertTrue(arguments.contains("audio=true"))
        XCTAssertFalse(arguments.contains("audio=false"))
        XCTAssertFalse(arguments.contains("audio_codec=opus"))
        XCTAssertFalse(arguments.contains("audio_bit_rate=16000"))
        XCTAssertFalse(arguments.contains("audio_source=output"))
        XCTAssertFalse(arguments.contains("audio_source=playback"))
        XCTAssertFalse(arguments.contains("audio_dup=true"))
    }

    func testServerArgumentsNeverPassStayAwake() {
        // stay_awake=true aborts the server natively on Samsung One UI.
        let arguments = ScrcpyServerHost.serverArguments(for: .init(scid: 1, localPort: 1))

        XCTAssertFalse(arguments.contains("stay_awake=true"))
    }

    /// The server refuses to start when the version argument differs from its
    /// own, so a jar swap without the constant (or the reverse) breaks mirroring.
    func testServerVersionArgumentMatchesTheBundledServer() throws {
        let arguments = ScrcpyServerHost.serverArguments(for: .init(scid: 1, localPort: 1))
        let entryPoint = try XCTUnwrap(arguments.firstIndex(of: "com.genymobile.scrcpy.Server"))
        XCTAssertEqual(arguments[entryPoint + 1], ScrcpyServerHost.serverVersion)

        let path = try XCTUnwrap(Tooling.scrcpyServerPath())
        let unzip = Process()
        let output = Pipe()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-p", path, "classes.dex"]
        unzip.standardOutput = output
        try unzip.run()
        let dex = output.fileHandleForReading.readDataToEndOfFile()
        unzip.waitUntilExit()

        // Dex strings are stored as a length byte, the text, then a NUL.
        let version = Data(ScrcpyServerHost.serverVersion.utf8)
        let entry = Data([UInt8(version.count)]) + version + Data([0])
        XCTAssertNotNil(dex.range(of: entry), "Bundled scrcpy-server is not \(ScrcpyServerHost.serverVersion)")
    }

    func testSamsungAudioStackCrashDetection() {
        XCTAssertTrue(ScrcpyServerHost.isSamsungAudioStackCrash(
            code: 134,
            output: """
            [server] INFO: Device: [samsung] samsung SM-S906B (Android 13)
            stack corruption detected (-fstack-protector)
            Aborted
            """
        ))

        XCTAssertFalse(ScrcpyServerHost.isSamsungAudioStackCrash(
            code: 0,
            output: "stack corruption detected (-fstack-protector)"
        ))
        XCTAssertFalse(ScrcpyServerHost.isSamsungAudioStackCrash(
            code: 134,
            output: "Device disconnected"
        ))
    }

    func testRecoverableAudioFailureDoesNotTreatBlankADBExitAsAudioFailure() {
        XCTAssertFalse(ScrcpyServerHost.isRecoverableAudioStartupFailure(code: 255, output: ""))
        XCTAssertFalse(ScrcpyServerHost.isRecoverableAudioStartupFailure(code: 15, output: "[server] INFO: Device disconnected"))
    }

    func testRecoverableAudioFailureCatchesAudioErrors() {
        XCTAssertTrue(ScrcpyServerHost.isRecoverableAudioStartupFailure(
            code: 1,
            output: "[server] ERROR: Audio capture failed"
        ))
        XCTAssertTrue(ScrcpyServerHost.isRecoverableAudioStartupFailure(
            code: 134,
            output: "stack corruption detected (-fstack-protector)"
        ))
    }
}
