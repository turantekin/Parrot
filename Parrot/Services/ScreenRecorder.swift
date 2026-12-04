import Foundation
import AppKit
import AVFoundation
import ScreenCaptureKit
import os

/// Records the screen beside a call's two audio tracks (opt-in).
///
/// Video only (the audio is already on disk as the "Them" and "Me" .caf files),
/// HEVC at a few frames a second, written as a fragmented .mov so a crash
/// mid-call still leaves a playable file. By default it records only the call
/// app's windows (Zoom, Teams, the browser running Meet), so other windows and
/// notifications stay out; Parrot's own windows are never in it.
///
/// Timing: ScreenCaptureKit stamps frames on the host clock, the same clock as
/// `systemUptime`, which is what the audio files start from
/// (`AudioCaptureManager.captureOrigin`). `startOffset` is how far into the
/// audio the first frame lands; playback shows video time = audio time − offset.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate {

    static let enabledKey = "screenRecordingEnabled"
    static let scopeKey = "screenRecordingScope"
    static let whenKey = "screenRecordingWhen"
    static let cameraPollSeconds: Double = 3

    enum When: String, CaseIterable {
        /// Default: only once a camera is on (a video call), so audio-only
        /// calls (WhatsApp, phone) get no video.
        case camera
        case always
        /// Only the Record screen button starts it.
        case manual
    }

    enum Scope: String, CaseIterable {
        /// Only the windows of the app holding the mic; the whole screen when
        /// no call app is found (an in-person meeting, a manual start).
        case callApp
        case display
    }

    /// Smooth enough for faces and screen shares, still small on disk
    /// (roughly 0.3–0.7 GB an hour at 1080p).
    static let framesPerSecond: Int32 = 10
    static let maxWidth = 1920

    private static let log = Logger(subsystem: "com.uygar.parrot", category: "screen")

    private(set) var outputURL: URL?
    /// Seconds from the audio's start to the first video frame.
    private(set) var startOffset: TimeInterval = 0
    /// What was captured, for the log and the meeting page.
    private(set) var capturedDescription = ""

    private var stream: SCStream?
    /// A file is open, from start() until stop() begins.
    private var hasFile = false
    /// Kept for resume(): what to capture, and at what size.
    private var callApps: [String] = []
    private var scope: Scope = .callApp
    private var pixelSize: (width: Int, height: Int) = (2, 2)
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var origin: TimeInterval = 0
    private var sessionStarted = false
    private var lastPTS: CMTime = .invalid
    private var droppedFrames = 0
    private var framesWritten = 0
    /// Every writer touch happens here: frames arrive on it, stop() hops onto it.
    private let queue = DispatchQueue(label: "com.uygar.parrot.screen", qos: .userInitiated)

    // MARK: - Permission

    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows macOS's Screen Recording prompt (once; after that, System Settings).
    @discardableResult
    static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    // MARK: - Start

    /// - Parameters:
    ///   - origin: `systemUptime` at which the audio tracks start.
    ///   - callApps: bundle ids holding the mic, from `CallDetector`.
    func start(origin: TimeInterval, callApps: [String], scope: Scope, in directory: URL, timestamp: String) async throws {
        self.origin = origin
        self.callApps = callApps
        self.scope = scope
        sessionStarted = false
        lastPTS = .invalid
        droppedFrames = 0
        framesWritten = 0
        startOffset = 0
        pauseRanges = []

        let source = try await pickSource()
        let size = Self.pixelSize(points: source.size, scale: Self.backingScale(of: source.display.displayID))
        pixelSize = size
        capturedDescription = source.description

        let url = directory.appendingPathComponent("screen_\(timestamp).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Fragments: what was written before a crash stays playable.
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Self.bitRate(width: size.width, height: size.height),
                AVVideoExpectedSourceFrameRateKey: Self.framesPerSecond,
                AVVideoMaxKeyFrameIntervalDurationKey: 10,
            ],
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw ScreenRecorderError.writerFailed("can't add video input") }
        writer.add(input)
        guard writer.startWriting() else {
            throw ScreenRecorderError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        queue.sync {
            self.writer = writer
            self.input = input
        }
        do {
            try await openStream(source.filter, size: size)
        } catch {
            queue.sync { writer.cancelWriting(); self.writer = nil; self.input = nil }
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        outputURL = url
        hasFile = true
        Self.log.log("screen recording: \(self.capturedDescription, privacy: .public) at \(size.width, privacy: .public)×\(size.height, privacy: .public), \(Self.framesPerSecond, privacy: .public) fps")
    }

    // MARK: - Pause / resume

    /// The capture is stopped but the file stays open; resume() carries on in
    /// the same file. The player holds the last frame across the gap, and the
    /// meeting page labels it "Screen paused" from `pauseRanges`.
    var isPaused: Bool { hasFile && stream == nil }

    /// Audio-clock seconds where each pause started and ended, in pairs.
    private(set) var pauseRanges: [Double] = []

    func pause() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
        pauseRanges.append(audioNow())
        Self.log.log("screen recording paused")
    }

    /// Picks the call window again (it may have moved or changed) and goes on
    /// writing at the same size.
    func resume() async throws {
        guard hasFile, stream == nil else { return }
        let source = try await pickSource()
        capturedDescription = source.description
        try await openStream(source.filter, size: pixelSize)
        pauseRanges.append(audioNow())
        Self.log.log("screen recording resumed: \(self.capturedDescription, privacy: .public)")
    }

    private func audioNow() -> Double { max(0, ProcessInfo.processInfo.systemUptime - origin) }

    // MARK: - Source and stream

    private struct Source {
        let filter: SCContentFilter
        let size: CGSize
        let display: SCDisplay
        let description: String
    }

    /// Best: the call window alone, cropped to its size, even when other
    /// windows cover it. Then the call app's windows on the full screen, then
    /// the whole screen. Parrot's own windows are never in it.
    private func pickSource() async throws -> Source {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ScreenRecorderError.permissionDenied
        }

        let callAppsFound = scope == .callApp
            ? content.applications.filter { app in callApps.contains { Self.matches(callID: $0, appID: app.bundleIdentifier) } }
            : []
        guard let display = Self.display(for: callAppsFound, in: content) ?? content.displays.first else {
            throw ScreenRecorderError.noDisplay
        }

        let pids = Set(callAppsFound.map(\.processID))
        let candidates = content.windows.filter {
            $0.isOnScreen && $0.windowLayer == 0
                && $0.frame.width >= Self.minWindowSide && $0.frame.height >= Self.minWindowSide
                && ($0.owningApplication.map { pids.contains($0.processID) } ?? false)
        }
        if let index = Self.bestWindow(candidates.map { (title: $0.title ?? "", area: $0.frame.width * $0.frame.height) }) {
            let window = candidates[index]
            return Source(filter: SCContentFilter(desktopIndependentWindow: window), size: window.frame.size,
                          display: display,
                          description: "window \"\(window.title ?? "")\" of \(window.owningApplication?.applicationName ?? "?")")
        }
        let displaySize = CGSize(width: display.width, height: display.height)
        if !callAppsFound.isEmpty {
            return Source(filter: SCContentFilter(display: display, including: callAppsFound, exceptingWindows: []),
                          size: displaySize, display: display,
                          description: callAppsFound.map(\.applicationName).joined(separator: ", "))
        }
        let own = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        return Source(filter: SCContentFilter(display: display, excludingApplications: own, exceptingWindows: []),
                      size: displaySize, display: display, description: "whole screen")
    }

    private func openStream(_ filter: SCContentFilter, size: (width: Int, height: Int)) async throws {
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: Self.framesPerSecond)
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = true
        config.queueDepth = 6
        config.capturesAudio = false
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
    }

    // MARK: - Stop

    /// A file is open (recording or paused). Cleared the moment stop() begins,
    /// so two callers can't both finish the same file.
    var isRunning: Bool { hasFile }

    /// Finishes the file. Returns its URL, or nil when no frame was written.
    func stop() async -> URL? {
        hasFile = false
        if let stream {
            self.stream = nil
            try? await stream.stopCapture()
        } else if pauseRanges.count % 2 == 1 {
            // Stopped while paused: the pause runs to the end.
            pauseRanges.append(audioNow())
        }
        let url = outputURL
        outputURL = nil
        let result: URL? = await withCheckedContinuation { cont in
            queue.async {
                guard let writer = self.writer, let input = self.input else { cont.resume(returning: nil); return }
                self.writer = nil
                self.input = nil
                guard self.sessionStarted, writer.status == .writing else {
                    writer.cancelWriting()
                    if let url { try? FileManager.default.removeItem(at: url) }
                    cont.resume(returning: nil)
                    return
                }
                input.markAsFinished()
                // A still screen sends no frames: end at "now" so the video runs
                // as long as the call, holding its last frame.
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                writer.endSession(atSourceTime: CMTimeMaximum(now, self.lastPTS))
                writer.finishWriting {
                    if writer.status != .completed {
                        Self.log.error("screen recording didn't finish: \(writer.error?.localizedDescription ?? "?", privacy: .public)")
                    }
                    cont.resume(returning: writer.status == .completed ? url : nil)
                }
            }
        }
        Self.log.log("screen recording stopped: \(self.framesWritten, privacy: .public) frames written, \(self.droppedFrames, privacy: .public) dropped, file \(result == nil ? "discarded" : "saved", privacy: .public)")
        return result
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, Self.isCompleteFrame(sampleBuffer),
              let writer, let input, writer.status == .writing else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !sessionStarted {
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
            startOffset = max(0, pts.seconds - origin)
        }
        if input.isReadyForMoreMediaData {
            input.append(sampleBuffer)
            lastPTS = pts
            framesWritten += 1
        } else {
            droppedFrames += 1
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Self.log.error("screen stream stopped: \(error.localizedDescription, privacy: .public)")
    }

    // MARK: - Pure helpers (checked by --profile-test)

    /// Whether audio time `t` falls in a paused stretch ([start, end] pairs;
    /// an unpaired last start runs to the end).
    static func isPaused(at t: Double, ranges: [Double]?) -> Bool {
        guard let ranges, !ranges.isEmpty else { return false }
        var i = 0
        while i < ranges.count {
            let start = ranges[i]
            let end = i + 1 < ranges.count ? ranges[i + 1] : .infinity
            if t >= start && t < end { return true }
            i += 2
        }
        return false
    }

    /// Smaller windows are toolbars, pickers and popovers, not the call.
    static let minWindowSide: CGFloat = 240

    /// Words in a call window's title ("Meet - abc-defg-hij", "Zoom Meeting").
    static let callTitleWords = ["meet", "zoom", "teams", "webex", "facetime", "huddle", "whereby", "jitsi", "call", "meeting"]

    /// Which window is the call: a title with a call word wins (so Meet's
    /// window beats your other Chrome windows), then the biggest.
    static func bestWindow(_ windows: [(title: String, area: CGFloat)]) -> Int? {
        func titled(_ title: String) -> Bool {
            let t = title.lowercased()
            return callTitleWords.contains { word in
                t.range(of: "\\b\(word)\\b", options: .regularExpression) != nil
            }
        }
        return windows.indices.max { a, b in
            let ta = titled(windows[a].title), tb = titled(windows[b].title)
            if ta != tb { return !ta }
            return windows[a].area < windows[b].area
        }
    }

    /// Whether a mic-holding process belongs to an app: the same id, or a
    /// helper of it ("com.google.Chrome.helper" → "com.google.Chrome").
    static func matches(callID: String, appID: String) -> Bool {
        guard !callID.isEmpty, !appID.isEmpty else { return false }
        return callID == appID || callID.hasPrefix(appID + ".") || appID.hasPrefix(callID + ".")
    }

    /// Pixels to capture: the display at its backing scale, capped at
    /// `maxWidth`, even numbers (the encoder wants them).
    static func pixelSize(points: CGSize, scale: CGFloat) -> (width: Int, height: Int) {
        guard points.width > 0, points.height > 0 else { return (2, 2) }
        var w = points.width * max(scale, 1)
        var h = points.height * max(scale, 1)
        if w > CGFloat(maxWidth) {
            h *= CGFloat(maxWidth) / w
            w = CGFloat(maxWidth)
        }
        let even = { (v: CGFloat) in max(2, Int(v.rounded()) & ~1) }
        return (even(w), even(h))
    }

    /// ~1 Mbit/s at 1080p and 10 fps (HEVC): text on shared slides stays sharp.
    static func bitRate(width: Int, height: Int) -> Int {
        max(300_000, Int(Double(width * height) * 0.5))
    }

    // MARK: - Private

    private static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }

    /// The display showing most of the call app's windows.
    private static func display(for apps: [SCRunningApplication], in content: SCShareableContent) -> SCDisplay? {
        guard !apps.isEmpty else { return nil }
        let pids = Set(apps.map(\.processID))
        let windows = content.windows.filter {
            $0.isOnScreen && ($0.owningApplication.map { pids.contains($0.processID) } ?? false)
        }
        return content.displays.max { a, b in
            overlap(windows, a.frame) < overlap(windows, b.frame)
        }
    }

    private static func overlap(_ windows: [SCWindow], _ frame: CGRect) -> CGFloat {
        windows.reduce(0) { sum, w in
            let r = w.frame.intersection(frame)
            return sum + (r.isNull ? 0 : r.width * r.height)
        }
    }

    private static func backingScale(of displayID: CGDirectDisplayID) -> CGFloat {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }?.backingScaleFactor ?? 2
    }
}

enum ScreenRecorderError: LocalizedError {
    case permissionDenied, noDisplay, writerFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Screen Recording permission is needed to record the screen. Allow Parrot in System Settings > Privacy & Security > Screen & System Audio Recording, then reopen it."
        case .noDisplay:
            "No display to record."
        case .writerFailed(let why):
            "Couldn't write the screen recording: \(why)"
        }
    }
}
