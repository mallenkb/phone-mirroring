import AppKit
import AVFoundation
import Darwin
import Foundation
import QuartzCore

// Pure move from AppModel.swift (2026-07-05): screenshots, screen recording
// (segmented around Android's screenrecord cap, merged on save), capture
// folders, and capture cue sounds — verbatim. Session-token remote paths and
// the orphan sweep are deliberate (never delete a previous session's
// un-pulled recording); see INVARIANTS.md before changing.
extension AppModel {

    // MARK: - Capture folders

    /// Reveals the most recently saved screenshot or recording in Finder.
    func revealLastCapture() {
        guard let url = lastCaptureURL,
              FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func chooseScreenshotFolder() {
        chooseCaptureFolder(title: "Choose Screenshot Folder") { [weak self] url in
            self?.setScreenshotFolder(url)
        }
    }

    func chooseRecordingFolder() {
        chooseCaptureFolder(title: "Choose Screen Recording Folder") { [weak self] url in
            self?.setRecordingFolder(url)
        }
    }

    func resetScreenshotFolder() {
        clearCaptureFolder(pathKey: Self.screenshotFolderPathDefaultsKey, bookmarkKey: Self.screenshotFolderBookmarkDefaultsKey)
        screenshotFolderPath = nil
    }

    func resetRecordingFolder() {
        clearCaptureFolder(pathKey: Self.recordingFolderPathDefaultsKey, bookmarkKey: Self.recordingFolderBookmarkDefaultsKey)
        recordingFolderPath = nil
    }

    func setScreenshotFolder(_ url: URL) {
        storeCaptureFolder(url, pathKey: Self.screenshotFolderPathDefaultsKey, bookmarkKey: Self.screenshotFolderBookmarkDefaultsKey)
        screenshotFolderPath = url.path
    }

    func setRecordingFolder(_ url: URL) {
        storeCaptureFolder(url, pathKey: Self.recordingFolderPathDefaultsKey, bookmarkKey: Self.recordingFolderBookmarkDefaultsKey)
        recordingFolderPath = url.path
    }

    func screenshotOutputDirectory() -> URL? {
        captureFolder(pathKey: Self.screenshotFolderPathDefaultsKey, bookmarkKey: Self.screenshotFolderBookmarkDefaultsKey)
    }

    func recordingOutputDirectory() -> URL? {
        captureFolder(pathKey: Self.recordingFolderPathDefaultsKey, bookmarkKey: Self.recordingFolderBookmarkDefaultsKey)
    }

    nonisolated static func clampedRecordingMaxMinutes(_ minutes: Int) -> Int {
        min(recordingMaxMinutesRange.upperBound, max(recordingMaxMinutesRange.lowerBound, minutes))
    }

    /// Not private: the `recordingMaxMinutes` property initializer lives in
    /// AppModel.swift while this helper moved to AppModel+Capture.swift.
    nonisolated static func loadRecordingMaxMinutes() -> Int {
        guard let stored = UserDefaults.standard.object(forKey: recordingMaxMinutesDefaultsKey) as? Int else {
            return recordingMaxMinutesDefault
        }
        return clampedRecordingMaxMinutes(stored)
    }

    /// The `--time-limit` value (seconds) for `screenrecord`, derived from the
    /// configured cap. Read on the main actor and captured before the detached
    /// recording task so it stays Sendable.
    var recordingTimeLimitSeconds: Int {
        Self.clampedRecordingMaxMinutes(recordingMaxMinutes) * 60
    }

    // MARK: - Capture folder storage

    private func chooseCaptureFolder(title: String, onSelection: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            onSelection(url)
        }
    }

    private func storeCaptureFolder(_ url: URL, pathKey: String, bookmarkKey: String) {
        UserDefaults.standard.set(url.path, forKey: pathKey)
        do {
            let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
        } catch {
            Logger.log("Could not store capture folder bookmark for \(url.path): \(error.localizedDescription)")
            UserDefaults.standard.removeObject(forKey: bookmarkKey)
        }
    }

    private func clearCaptureFolder(pathKey: String, bookmarkKey: String) {
        UserDefaults.standard.removeObject(forKey: pathKey)
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
    }

    private func captureFolder(pathKey: String, bookmarkKey: String) -> URL? {
        if let data = UserDefaults.standard.data(forKey: bookmarkKey) {
            do {
                var stale = false
                let url = try URL(
                    resolvingBookmarkData: data,
                    options: [.withSecurityScope],
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                )
                if stale {
                    storeCaptureFolder(url, pathKey: pathKey, bookmarkKey: bookmarkKey)
                }
                return url
            } catch {
                Logger.log("Could not resolve capture folder bookmark: \(error.localizedDescription)")
            }
        }

        guard let path = UserDefaults.standard.string(forKey: pathKey), !path.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    // MARK: - Capture cues

    enum CaptureCueKind: Equatable {
        case screenshot(wasCopied: Bool)
        case recordingStarted
        case recordingSaving
        case recordingStopped
    }

    struct CaptureCue: Equatable, Identifiable {
        let id = UUID()
        let kind: CaptureCueKind

        var title: String {
            switch kind {
            case .screenshot(let wasCopied): return wasCopied ? "Screenshot copied" : "Screenshot saved"
            case .recordingStarted: return "Recording started"
            case .recordingSaving: return "Saving recording..."
            case .recordingStopped: return "Recording saved"
            }
        }

        var symbolName: String {
            switch kind {
            case .screenshot: return "camera.fill"
            case .recordingStarted: return "record.circle.fill"
            case .recordingSaving: return "arrow.triangle.2.circlepath"
            case .recordingStopped: return "checkmark.circle.fill"
            }
        }

        var isPersistent: Bool {
            kind == .recordingSaving
        }
    }

    private func presentCaptureCue(_ kind: CaptureCueKind) {
        captureCue = CaptureCue(kind: kind)
        switch kind {
        case .recordingStarted: playCaptureSound(.recordingStarted)
        case .screenshot, .recordingSaving: break
        case .recordingStopped: playCaptureSound(.recordingStopped)
        }
    }

    private enum CaptureSound {
        case shutter
        case recordingStarted
        case recordingStopped
    }

    /// Plays a distinct cue per capture action: the real macOS shutter for
    /// screenshots, and the dedicated screen-recording start/stop chimes for
    /// recording (distinct ascending "begin" and descending "end" tones). These
    /// ship inside CoreAudio.component (not in `NSSound(named:)`'s search path),
    /// so we load them by file path, then fall back to named system sounds, then
    /// a beep. `retainedCaptureSound` keeps the player alive until playback
    /// finishes (a local NSSound would be deallocated immediately).
    private func playCaptureSound(_ sound: CaptureSound) {
        guard !Logger.isRunningUnderXCTest else { return }
        let fileCandidates: [String]
        let namedFallbacks: [String]
        switch sound {
        case .shutter:
            fileCandidates = ["Grab.aif", "Shutter.aif"]   // real screenshot shutter
            namedFallbacks = ["Tink", "Pop"]
        case .recordingStarted:
            fileCandidates = ["begin_record.caf"]           // recording-start chime
            namedFallbacks = ["Bottle", "Pop"]
        case .recordingStopped:
            fileCandidates = ["end_record.caf"]             // recording-stop chime
            namedFallbacks = ["Glass", "Submarine"]
        }

        for directory in Self.systemSoundsDirectories {
            for file in fileCandidates {
                if let sound = NSSound(contentsOfFile: directory + file, byReference: true), sound.play() {
                    retainedCaptureSound = sound
                    return
                }
            }
        }
        for name in namedFallbacks {
            if let sound = NSSound(named: NSSound.Name(name)), sound.play() {
                retainedCaptureSound = sound
                return
            }
        }
        NSSound.beep()
    }

    /// Known homes of the capture cue sounds, most likely first. Apple has
    /// relocated system sounds between releases; a miss in every directory
    /// falls through to the named-sound / beep fallbacks above, so a future
    /// move degrades the cue rather than silencing it.
    private static let systemSoundsDirectories = [
        "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/",
        "/System/Library/Sounds/"
    ]

    // MARK: - Screenshot & screen recording

    func takeScreenshot() {
        let serial = selectedDevice.adbSerial
        let outputDirectory = screenshotOutputDirectory()
        // Play the shutter immediately, then confirm the actual result after saving.
        playCaptureSound(.shutter)
        Task {
            let result = await Task.detached { () -> Result<URL, MediaCaptureService.ScreenshotError> in
                let didAccess = outputDirectory?.startAccessingSecurityScopedResource() ?? false
                defer {
                    if didAccess {
                        outputDirectory?.stopAccessingSecurityScopedResource()
                    }
                }
                return MediaCaptureService.captureScreenshot(serial: serial, outputDirectory: outputDirectory)
            }.value

            switch result {
            case .success(let url):
                Logger.log("Saved screenshot: \(url.path)")
                self.lastCaptureURL = url
                let wasCopied = self.copyScreenshotToClipboard(at: url)
                self.presentScreenshotFeedback(for: url, wasCopied: wasCopied)
            case .failure(.adbMissing):
                self.reportError("Screenshot failed", "adb wasn’t found. Install Android platform-tools and try again.")
            case .failure(.emptyOutput):
                self.reportError("Screenshot failed", "The phone returned an empty image. Make sure the screen is on and try again.")
            case .failure(.commandFailed(let message)):
                Logger.log("Screenshot failed: \(message)")
                self.reportError("Screenshot failed", Self.mirrorFailureMessage(for: NSError(domain: "screenshot", code: 0, userInfo: [NSLocalizedDescriptionKey: message])))
            }
        }
    }

    /// Puts a freshly captured screenshot on the clipboard as well as on disk,
    /// matching what macOS' own screenshot tool does when its target is set to
    /// the clipboard: paste straight into a message instead of going hunting in
    /// Finder. The file is still written, so Reveal in Finder and the capture
    /// folder preference keep working.
    ///
    /// Only the PNG data goes on the pasteboard — deliberately not the file URL.
    /// An item carrying both makes some apps attach the file rather than inline
    /// the image, which is the opposite of what "copy to clipboard" is for.
    /// - Parameter pasteboard: injectable so tests never clobber the user's own
    ///   clipboard.
    @discardableResult
    func copyScreenshotToClipboard(
        at url: URL,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            Logger.log("Screenshot clipboard copy skipped: could not read \(url.lastPathComponent)")
            return false
        }
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            Logger.log("Screenshot clipboard copy failed for \(url.lastPathComponent)")
            return false
        }
        Logger.log("Copied screenshot to clipboard: \(url.lastPathComponent)")
        return true
    }

    func presentScreenshotFeedback(for url: URL, wasCopied: Bool) {
        let kind = CaptureCueKind.screenshot(wasCopied: wasCopied)
        guard screenshotPreviewEnabled else {
            presentCaptureCue(kind)
            return
        }
        ScreenshotPreviewController.shared.show(
            url: url,
            title: CaptureCue(kind: kind).title,
            beside: mirrorSession?.window,
            onDelete: { [weak self] in self?.deleteCapture(url) }
        )
    }

    /// Moves a capture to the Trash, where the user can still get it back.
    func deleteCapture(_ url: URL) {
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            if lastCaptureURL == url { lastCaptureURL = nil }
        } catch {
            Logger.log("Deleting capture failed: \(error.localizedDescription)")
            reportError("Couldn’t delete the screenshot", "It’s still in your screenshots folder.")
        }
    }

    func toggleScreenRecording() {
        if isRecording {
            isRecording = false
            DiagnosticsService.shared.capture(.recordingStopped)
            stopScreenRecordingCleanup()
        } else {
            startScreenRecording()
        }
    }

    private func startScreenRecording() {
        guard !isFinalizingRecording else {
            reportError("Recording is still saving", "Wait for the previous recording to finish saving and try again.")
            return
        }
        guard let serial = selectedDevice.adbSerial, !serial.isEmpty else {
            reportError("Recording couldn’t start", "Connect a phone and try again.")
            return
        }
        screenRecordingSerial = serial
        isRecording = true
        DiagnosticsService.shared.capture(.recordingStarted)
        presentCaptureCue(.recordingStarted)
        screenRecordingRemotePaths = []
        screenRecordingSessionToken = UUID().uuidString.lowercased()
        let sessionToken = screenRecordingSessionToken
        resetScreenRecordingTouchTimeline()
        let adb = self.adb
        let timeLimitSeconds = recordingTimeLimitSeconds
        // Sweep segments orphaned by crashed sessions — their session-scoped
        // names mean nothing else ever deletes them. Age-gated (>24h) so a
        // just-recorded file that hasn't been pulled yet is never touched.
        Task.detached(priority: .utility) {
            _ = adb.run(Self.adbDeviceArguments(serial: serial) + [
                "shell",
                "find /sdcard -maxdepth 1 -type f -name 'phonerelay-record-????????-????-????-????-????????????-[0-9]*.mp4' -mtime +0 -delete 2>/dev/null"
            ], timeout: 10)
        }
        Task { [weak self] in
            let alreadyRunning = await Task.detached {
                Self.androidScreenRecordingIsRunning(adb: adb, serial: serial)
            }.value

            guard let self, self.isRecording, self.screenRecordingSessionToken == sessionToken else { return }
            if alreadyRunning != false {
                self.isRecording = false
                self.screenRecordingSerial = nil
                self.captureCue = nil
                self.reportError("Recording couldn’t start", alreadyRunning == true
                    ? "Stop the recording already running on the phone and try again."
                    : "Couldn’t check the phone’s recording status. Check the connection and try again.")
                return
            }

            await self.enableRecordingTouchIndicators(adb: adb, serial: serial)
            guard self.screenRecordingSessionToken == sessionToken else { return }
            guard self.isRecording else {
                self.restoreRecordingTouchIndicatorsIfNeeded()
                return
            }
            self.startScreenRecordingMonitor(serial: serial, totalLimitSeconds: timeLimitSeconds)
        }
    }

    /// Not private: the mirror lifecycle in AppModel.swift stops recording
    /// when a session ends/switches transports (pure-move split).
    func stopScreenRecordingCleanup() {
        restoreRecordingTouchIndicatorsIfNeeded()
        let monitor = screenRecordingMonitorTask
        monitor?.cancel()
        screenRecordingMonitorTask = nil
        let recordingSerial = screenRecordingSerial
        screenRecordingSerial = nil
        let remotePaths = screenRecordingRemotePaths
        screenRecordingRemotePaths = []
        let touchEvents = screenRecordingTouchEvents
        let segmentStarts = screenRecordingSegmentStarts
        let touchSize = screenRecordingTouchSize
        resetScreenRecordingTouchTimeline()
        // A stop during startup has no process to interrupt or segment to save.
        guard let serial = recordingSerial, !remotePaths.isEmpty else {
            captureCue = nil
            return
        }
        presentCaptureCue(.recordingSaving)
        isFinalizingRecording = true
        let adb = self.adb
        let sessionToken = screenRecordingSessionToken
        let outputDirectory = recordingOutputDirectory()
        Task { [weak self] in
            // A detached adb launch can outlive cancellation of its monitor.
            // Wait for it, then signal only processes writing this session's files.
            await monitor?.value
            await Task.detached {
                _ = adb.run(Self.adbDeviceArguments(serial: serial) + [
                    "shell",
                    "pkill -2 -f '\(Self.recordingProcessPattern(sessionToken))' >/dev/null 2>&1"
                ])
            }.value
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let result = await Task.detached { () async -> Result<URL, RecordingError> in
                // A failed signal or slow finalization must not lead to pulling
                // and deleting a file the phone is still writing.
                guard Self.androidScreenRecordingIsRunning(adb: adb, serial: serial) == false else {
                    return .failure(.runtime("Couldn’t confirm that recording stopped. The files remain on the phone."))
                }
                let didAccess = outputDirectory?.startAccessingSecurityScopedResource() ?? false
                defer {
                    if didAccess {
                        outputDirectory?.stopAccessingSecurityScopedResource()
                    }
                }
                do {
                    let directory = try MediaCaptureService.outputDirectory(outputDirectory)
                    let finalURL = directory.appendingPathComponent(MediaCaptureService.filename(
                        kind: "Screen-Recording",
                        extension: "mp4"
                    ))
                    // Keep partial pulls and concurrent saves out of one another's way.
                    let staging = directory.appendingPathComponent(".PhoneRelay-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
                    defer { try? FileManager.default.removeItem(at: staging) }
                    let url = staging.appendingPathComponent(finalURL.lastPathComponent)
                    var pulledSegments: [URL] = []
                    for (index, remotePath) in remotePaths.enumerated() {
                        let destination = remotePaths.count == 1
                            ? url
                            : staging.appendingPathComponent("segment-\(index).mp4")
                        let pull = adb.runResult(Self.adbDeviceArguments(serial: serial) + [
                            "pull", remotePath,
                            destination.path
                        ], timeout: 120)
                        guard pull.succeeded else {
                            return .failure(.pullFailed(Self.oneLine(pull.output)))
                        }
                        let asset = AVURLAsset(url: destination)
                        let tracks = try await asset.loadTracks(withMediaType: .video)
                        guard !tracks.isEmpty else {
                            return .failure(.runtime("Recording segment \(index + 1) has no video track."))
                        }
                        pulledSegments.append(destination)
                    }
                    let touchTimelineEvents = await Self.touchTimelineEvents(
                        events: touchEvents,
                        segmentStarts: segmentStarts,
                        segmentURLs: pulledSegments
                    )
                    if pulledSegments.count > 1 {
                        try await Self.mergeRecordingSegments(pulledSegments, into: url)
                    }
                    if !touchTimelineEvents.isEmpty {
                        do {
                            try await Self.renderTouchIndicators(
                                in: url,
                                events: touchTimelineEvents,
                                touchSize: touchSize
                            )
                        } catch {
                            Logger.log("Recording touch indicator overlay failed: \(error.localizedDescription)")
                        }
                    }
                    guard FileManager.default.fileExists(atPath: url.path) else {
                        return .failure(.runtime("The recording was not left at the expected save path after touch overlay processing."))
                    }
                    try FileManager.default.moveItem(at: url, to: finalURL)
                    _ = adb.run(Self.adbDeviceArguments(serial: serial) + [
                        "shell",
                        "rm -f \(remotePaths.joined(separator: " ")) >/dev/null 2>&1"
                    ])
                    return .success(finalURL)
                } catch {
                    return .failure(.runtime(error.localizedDescription))
                }
            }.value

            self?.isFinalizingRecording = false
            switch result {
            case .success(let url):
                Logger.log("Saved screen recording: \(url.path)")
                self?.lastCaptureURL = url
                self?.presentCaptureCue(.recordingStopped)
                DiagnosticsService.shared.capture(.recordingSaved)
            case .failure(.pullFailed(let message)):
                Logger.log("Screen recording pull failed: \(message)")
                DiagnosticsService.shared.capture(.recordingFailed, properties: [
                    "failure_reason": DiagnosticsService.failureReason(for: message).rawValue
                ])
                self?.captureCue = nil
                self?.reportError("Recording didn’t save", "Couldn’t copy the recording off the phone. Keep it connected until the save finishes.")
            case .failure(.runtime(let message)):
                Logger.log("Screen recording save failed: \(message)")
                DiagnosticsService.shared.capture(.recordingFailed, properties: [
                    "failure_reason": DiagnosticsService.failureReason(for: message).rawValue
                ])
                self?.captureCue = nil
                self?.reportError("Recording didn’t save", Self.mirrorFailureMessage(for: NSError(domain: "recording", code: 0, userInfo: [NSLocalizedDescriptionKey: message])))
            }
        }
    }

    private func startScreenRecordingMonitor(serial: String, totalLimitSeconds: Int? = nil) {
        screenRecordingMonitorTask?.cancel()
        let adb = self.adb
        let sessionToken = screenRecordingSessionToken
        screenRecordingMonitorTask = Task { [weak self] in
            let startedAt = Date()
            let maxEndDate = totalLimitSeconds.map { startedAt.addingTimeInterval(TimeInterval($0)) }
            var segmentIndex = 0
            while !Task.isCancelled {
                guard let self, self.isRecording else { return }
                let remaining = maxEndDate.map { max(1, Int($0.timeIntervalSinceNow.rounded(.down))) }
                    ?? Self.screenRecordingSegmentSeconds
                if remaining <= 1 {
                    self.isRecording = false
                    self.screenRecordingMonitorTask = nil
                    self.stopScreenRecordingCleanup()
                    return
                }
                let segmentSeconds = min(Self.screenRecordingSegmentSeconds, remaining)
                let remotePath = "/sdcard/phonerelay-record-\(sessionToken)-\(segmentIndex).mp4"
                self.screenRecordingRemotePaths.append(remotePath)
                let output = await Task.detached {
                    adb.run(Self.adbDeviceArguments(serial: serial) + [
                        "shell",
                        "screenrecord --time-limit \(segmentSeconds) \(remotePath) >/dev/null 2>&1 & echo started"
                    ])
                }.value
                guard !Task.isCancelled, self.isRecording, self.screenRecordingSessionToken == sessionToken else { return }
                guard output.lowercased().contains("started") else {
                    self.isRecording = false
                    self.screenRecordingMonitorTask = nil
                    self.resetScreenRecordingTouchTimeline()
                    self.restoreRecordingTouchIndicatorsIfNeeded()
                    return
                }
                self.noteScreenRecordingSegmentStarted(index: segmentIndex)

                var waitedSeconds = 0
                while !Task.isCancelled && waitedSeconds < segmentSeconds {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    waitedSeconds += 5
                    guard !Task.isCancelled, self.isRecording else { return }
                    let running = await Task.detached {
                        Self.androidScreenRecordingIsRunning(adb: adb, serial: serial)
                    }.value
                    if running == false {
                        break
                    }
                }
                segmentIndex += 1
            }
        }
    }

    func noteScreenRecordingTouch(at normalized: CGPoint, isMove: Bool = false, now: Date = Date()) {
        guard isRecording else { return }
        if isMove {
            if let lastScreenRecordingTouchMoveAt,
               now.timeIntervalSince(lastScreenRecordingTouchMoveAt) < 0.06 {
                return
            }
            lastScreenRecordingTouchMoveAt = now
        }

        screenRecordingTouchEvents.append(ScreenRecordingTouchEvent(
            normalizedX: min(1, max(0, Double(normalized.x))),
            normalizedY: min(1, max(0, Double(normalized.y))),
            occurredAt: now,
            intensity: isMove ? 0.7 : 1
        ))
    }

    func noteScreenRecordingScroll(at normalized: CGPoint, now: Date = Date()) {
        guard isRecording else { return }
        if let lastScreenRecordingScrollAt,
           now.timeIntervalSince(lastScreenRecordingScrollAt) < 0.10 {
            return
        }
        lastScreenRecordingScrollAt = now
        screenRecordingTouchEvents.append(ScreenRecordingTouchEvent(
            normalizedX: min(1, max(0, Double(normalized.x))),
            normalizedY: min(1, max(0, Double(normalized.y))),
            occurredAt: now,
            intensity: 0.92
        ))
    }

    private func resetScreenRecordingTouchTimeline() {
        screenRecordingTouchEvents = []
        screenRecordingSegmentStarts = []
        lastScreenRecordingTouchMoveAt = nil
        lastScreenRecordingScrollAt = nil
    }

    private func noteScreenRecordingSegmentStarted(index: Int, at date: Date = Date()) {
        screenRecordingSegmentStarts.append(ScreenRecordingSegmentStart(index: index, startedAt: date))
    }

    nonisolated private static func mergeRecordingSegments(_ segmentURLs: [URL], into outputURL: URL) async throws {
        try? FileManager.default.removeItem(at: outputURL)
        let composition = AVMutableComposition()
        guard let compositionVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw RecordingError.runtime("Could not prepare video track.")
        }
        let compositionAudioTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        )
        var cursor = CMTime.zero
        for segmentURL in segmentURLs {
            let asset = AVURLAsset(url: segmentURL)
            let range = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
            if let videoTrack = try await asset.loadTracks(withMediaType: .video).first {
                try compositionVideoTrack.insertTimeRange(range, of: videoTrack, at: cursor)
            }
            if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first,
               let compositionAudioTrack {
                try compositionAudioTrack.insertTimeRange(range, of: audioTrack, at: cursor)
            }
            cursor = CMTimeAdd(cursor, range.duration)
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw RecordingError.runtime("Could not prepare recording export.")
        }
        export.outputURL = outputURL
        export.outputFileType = .mp4
        await withCheckedContinuation { continuation in
            export.exportAsynchronously {
                continuation.resume()
            }
        }
        if let error = export.error {
            throw RecordingError.runtime(error.localizedDescription)
        }
        guard export.status == .completed else {
            throw RecordingError.runtime("Recording export ended with status \(export.status.rawValue).")
        }
    }

    nonisolated static func screenRecordingTouchTimelineEvents(
        events: [ScreenRecordingTouchEvent],
        segmentStarts: [ScreenRecordingSegmentStart],
        segmentDurations: [Double]
    ) -> [ScreenRecordingTouchTimelineEvent] {
        guard !events.isEmpty, !segmentStarts.isEmpty, !segmentDurations.isEmpty else { return [] }

        let orderedSegments = segmentStarts
            .filter { $0.index >= 0 && $0.index < segmentDurations.count }
            .sorted { $0.index < $1.index }
        guard !orderedSegments.isEmpty else { return [] }

        var mapped: [ScreenRecordingTouchTimelineEvent] = []
        var videoCursor = 0.0
        for segment in orderedSegments {
            let duration = segmentDurations[segment.index]
            guard duration.isFinite, duration > 0 else { continue }
            let segmentStart = segment.startedAt
            let segmentEnd = segmentStart.addingTimeInterval(duration)
            for event in events where event.occurredAt >= segmentStart && event.occurredAt <= segmentEnd {
                let secondsIntoSegment = event.occurredAt.timeIntervalSince(segmentStart)
                mapped.append(ScreenRecordingTouchTimelineEvent(
                    normalizedX: event.normalizedX,
                    normalizedY: event.normalizedY,
                    seconds: videoCursor + min(duration, max(0, secondsIntoSegment)),
                    intensity: event.intensity
                ))
            }
            videoCursor += duration
        }

        return mapped.sorted { $0.seconds < $1.seconds }
    }

    nonisolated private static func touchTimelineEvents(
        events: [ScreenRecordingTouchEvent],
        segmentStarts: [ScreenRecordingSegmentStart],
        segmentURLs: [URL]
    ) async -> [ScreenRecordingTouchTimelineEvent] {
        guard !events.isEmpty, !segmentStarts.isEmpty, !segmentURLs.isEmpty else { return [] }
        var durations: [Double] = []
        for segmentURL in segmentURLs {
            let asset = AVURLAsset(url: segmentURL)
            guard let duration = try? await asset.load(.duration).seconds,
                  duration.isFinite,
                  duration > 0
            else {
                durations.append(0)
                continue
            }
            durations.append(duration)
        }
        return screenRecordingTouchTimelineEvents(
            events: events,
            segmentStarts: segmentStarts,
            segmentDurations: durations
        )
    }

    nonisolated static func renderTouchIndicators(
        in videoURL: URL,
        events: [ScreenRecordingTouchTimelineEvent],
        touchSize: ScreenRecordingTouchSize = .max
    ) async throws {
        guard !events.isEmpty else { return }
        let outputURL = videoURL
            .deletingLastPathComponent()
            .appendingPathComponent(".PhoneRelay-touch-overlay-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: outputURL)
        var installedOverlay = false
        defer {
            if !installedOverlay {
                try? FileManager.default.removeItem(at: outputURL)
            }
        }

        do {
            let asset = AVURLAsset(url: videoURL)
            let duration = try await asset.load(.duration)
            guard let sourceVideoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                throw RecordingError.runtime("Could not load recording video track.")
            }

            let composition = AVMutableComposition()
            guard let videoTrack = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                throw RecordingError.runtime("Could not prepare touch overlay video track.")
            }
            try videoTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration),
                of: sourceVideoTrack,
                at: .zero
            )

            if let sourceAudioTrack = try await asset.loadTracks(withMediaType: .audio).first,
               let audioTrack = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
               ) {
                try audioTrack.insertTimeRange(
                    CMTimeRange(start: .zero, duration: duration),
                    of: sourceAudioTrack,
                    at: .zero
                )
            }

            let naturalSize = try await sourceVideoTrack.load(.naturalSize)
            let preferredTransform = try await sourceVideoTrack.load(.preferredTransform)
            let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
            let renderSize = CGSize(
                width: max(1, abs(transformedRect.width)),
                height: max(1, abs(transformedRect.height))
            )
            let normalizedTransform = preferredTransform.concatenating(CGAffineTransform(
                translationX: transformedRect.minX < 0 ? -transformedRect.minX : 0,
                y: transformedRect.minY < 0 ? -transformedRect.minY : 0
            ))

            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
            layerInstruction.setTransform(normalizedTransform, at: .zero)
            instruction.layerInstructions = [layerInstruction]

            let videoComposition = AVMutableVideoComposition()
            videoComposition.renderSize = renderSize
            videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
            videoComposition.instructions = [instruction]

            let parentLayer = CALayer()
            let videoLayer = CALayer()
            let overlayLayer = CALayer()
            let frame = CGRect(origin: .zero, size: renderSize)
            parentLayer.frame = frame
            videoLayer.frame = frame
            overlayLayer.frame = frame
            parentLayer.addSublayer(videoLayer)
            parentLayer.addSublayer(overlayLayer)

            addTouchIndicatorLayers(events, to: overlayLayer, renderSize: renderSize, touchSize: touchSize)
            videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(
                postProcessingAsVideoLayer: videoLayer,
                in: parentLayer
            )

            guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
                throw RecordingError.runtime("Could not prepare touch overlay export.")
            }
            export.outputURL = outputURL
            export.outputFileType = .mp4
            export.videoComposition = videoComposition
            await withCheckedContinuation { continuation in
                export.exportAsynchronously {
                    continuation.resume()
                }
            }
            if let error = export.error {
                throw RecordingError.runtime(error.localizedDescription)
            }
            guard export.status == .completed else {
                throw RecordingError.runtime("Touch overlay export ended with status \(export.status.rawValue).")
            }
        }

        try replaceRecording(at: videoURL, withOverlayAt: outputURL)
        installedOverlay = true
    }

    nonisolated private static func replaceRecording(at videoURL: URL, withOverlayAt overlayURL: URL) throws {
        let result = overlayURL.path.withCString { sourcePath in
            videoURL.path.withCString { destinationPath in
                Darwin.rename(sourcePath, destinationPath)
            }
        }
        guard result == 0 else {
            let message = String(cString: strerror(errno))
            throw RecordingError.runtime("Could not replace recording with touch overlay: \(message)")
        }
        guard FileManager.default.fileExists(atPath: videoURL.path) else {
            throw RecordingError.runtime("Touch overlay export did not create the final recording.")
        }
    }

    // A lane reuses one dot for touches that have finished fading before
    // the next one starts. Its animation count is independent of clip length.
    nonisolated static func touchLanes(_ events: [ScreenRecordingTouchTimelineEvent])
        -> [[ScreenRecordingTouchTimelineEvent]] {
        var lanes: [[ScreenRecordingTouchTimelineEvent]] = []
        for event in events {
            let duration = event.intensity >= 0.9 ? 0.62 : 0.42
            if let index = lanes.firstIndex(where: { lane in
                guard let last = lane.last else { return false }
                return last.intensity == event.intensity && last.seconds + duration < event.seconds
            }) {
                lanes[index].append(event)
            } else { lanes.append([event]) }
        }
        return lanes
    }

    nonisolated private static func addTouchIndicatorLayers(
        _ events: [ScreenRecordingTouchTimelineEvent],
        to overlayLayer: CALayer,
        renderSize: CGSize,
        touchSize: ScreenRecordingTouchSize
    ) {
        for lane in touchLanes(events) {
            guard let event = lane.first, let last = lane.last else { continue }
            let diameter = max(
                touchSize.minimumDiameter,
                min(renderSize.width, renderSize.height) * touchSize.recordingDiameterScale
            )
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            dot.position = CGPoint(
                x: event.normalizedX * renderSize.width,
                y: (1 - event.normalizedY) * renderSize.height
            )
            dot.cornerRadius = diameter / 2
            dot.backgroundColor = NSColor.white.withAlphaComponent(0.38 * event.intensity).cgColor
            dot.borderColor = NSColor.white.withAlphaComponent(0.95 * event.intensity).cgColor
            dot.borderWidth = max(2, diameter * 0.07)
            dot.opacity = 0
            overlayLayer.addSublayer(dot)

            let fade = event.intensity >= 0.9 ? 0.62 : 0.42
            let duration = last.seconds - event.seconds + fade
            var times: [NSNumber] = []
            var positions: [NSValue] = []
            var opacities: [Double] = []
            var scales: [Double] = []
            for touch in lane {
                let point = NSValue(point: CGPoint(x: touch.normalizedX * renderSize.width,
                                                   y: (1 - touch.normalizedY) * renderSize.height))
                for fraction in [0.0, 0.16, 0.46, 1.0] {
                    times.append(NSNumber(value: (touch.seconds - event.seconds + fade * fraction) / duration))
                    positions.append(point)
                }
                opacities.append(contentsOf: [0, 0.95 * touch.intensity, 0.62 * touch.intensity, 0])
                scales.append(contentsOf: [0.34, 0.82, 1.18, 1.62])
            }
            let position = CAKeyframeAnimation(keyPath: "position")
            position.values = positions
            let opacity = CAKeyframeAnimation(keyPath: "opacity")
            opacity.values = opacities
            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = scales
            let animations = [position, opacity, scale]
            for animation in animations { animation.keyTimes = times }
            let group = CAAnimationGroup()
            group.animations = animations
            group.beginTime = AVCoreAnimationBeginTimeAtZero + event.seconds
            group.duration = duration
            group.isRemovedOnCompletion = false
            group.fillMode = .both
            dot.add(group, forKey: "touch-indicator")
        }
    }

    nonisolated private static func recordingProcessPattern(_ sessionToken: String) -> String {
        "^(/system/bin/)?screenrecord --time-limit [0-9]+ /sdcard/phonerelay-record-\(sessionToken)-[0-9]+[.]mp4[[:space:]]*$"
    }

    nonisolated private static func androidScreenRecordingIsRunning(adb: ADBController, serial: String) -> Bool? {
        let result = adb.runResult(Self.adbDeviceArguments(serial: serial) + [
            "shell",
            "pgrep -x screenrecord >/dev/null 2>&1; case $? in 0) echo running;; 1) echo stopped;; *) exit 2;; esac"
        ])
        guard result.succeeded else { return nil }
        switch result.output.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "running": return true
        case "stopped": return false
        default: return nil
        }
    }

    private func enableRecordingTouchIndicators(adb: ADBController, serial: String?) async {
        screenRecordingTouchIndicatorsEnabled = true
        screenRecordingTouchIndicatorSerial = serial
        let output = await Task.detached(priority: .utility) {
            Self.setAndroidTouchIndicators(adb: adb, serial: serial, showTouches: true)
        }.value
        if output.isEmpty {
            Logger.log("Recording enabled Android touch indicators")
        } else {
            Logger.log("Recording enabled Android touch indicators: \(output)")
        }
    }

    /// Not private: shutdown in AppModel.swift may need synchronous cleanup.
    func restoreRecordingTouchIndicatorsIfNeeded(async: Bool = true) {
        guard screenRecordingTouchIndicatorsEnabled else { return }
        let serial = screenRecordingTouchIndicatorSerial
        screenRecordingTouchIndicatorsEnabled = false
        screenRecordingTouchIndicatorSerial = nil
        // Ownership arbitration: Presentation Mode shares these Android
        // settings. Whichever feature releases LAST writes the disable —
        // turning touches off here while Presentation Mode is still on would
        // silently break it (its toggle would lie).
        guard !presentationModeEnabled else {
            Logger.log("Recording released touch indicators; Presentation Mode still owns them")
            return
        }
        let adb = self.adb

        let restore = {
            let output = Self.setAndroidTouchIndicators(adb: adb, serial: serial, showTouches: false)
            if output.isEmpty {
                Logger.log("Recording disabled Android touch indicators")
            } else {
                Logger.log("Recording disabled Android touch indicators: \(output)")
            }
        }
        if async {
            Task.detached(priority: .utility) {
                restore()
            }
        } else {
            restore()
        }
    }

    nonisolated private static func setAndroidTouchIndicators(
        adb: ADBController,
        serial: String?,
        showTouches: Bool
    ) -> String {
        let showOutput = adb.run(Self.adbDeviceArguments(serial: serial) + [
            "shell",
            "settings",
            "put",
            "system",
            "show_touches",
            showTouches ? "1" : "0"
        ], timeout: 2)
        let pointerOutput = adb.run(Self.adbDeviceArguments(serial: serial) + [
            "shell",
            "settings",
            "put",
            "system",
            "pointer_location",
            "0"
        ], timeout: 2)
        return Self.oneLine([showOutput, pointerOutput].joined(separator: " "))
    }

    private enum RecordingError: Error {
        case pullFailed(String)
        case runtime(String)
    }
}
