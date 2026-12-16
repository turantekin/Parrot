import SwiftUI
import AppKit
import AVKit
import os

/// The call's screen recording on the meeting page, driven by
/// the audio player bar. It has no controls of its own: play, pause, the
/// scrubber, speed and clicking a transcript line all move it, because they
/// all move `time`.
struct ScreenVideoPanel: View {
    let url: URL
    /// Seconds into the audio where the video starts.
    let offset: TimeInterval
    /// The audio player's position.
    let time: TimeInterval
    let isPlaying: Bool
    let rate: Float
    /// The meeting's title, for the pop-out window.
    var title = "Screen"
    /// Paused stretches, audio-time [start, end] pairs.
    var pauses: [Double]? = nil

    @State private var driver = VideoDriver()
    @State private var expanded = true

    /// Tall enough to read a shared slide; the tabs below still get room.
    static let maxHeight: CGFloat = 460
    /// Never squeezed below this by the tabs (a small window gave it ~130 pt).
    static let minHeight: CGFloat = 240

    /// Why the picture stands still at this point of the call.
    private var note: String? {
        // Only for a video that started mid-call (camera on later).
        if offset >= 1, time < offset { return "Screen recording starts at \(Duration.seconds(offset).formatted(.time(pattern: .minuteSecond)))" }
        return ScreenRecorder.isPaused(at: time, ranges: pauses) ? "Screen paused" : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    expanded.toggle()
                } label: {
                    Label(expanded ? "Hide screen" : "Show screen",
                          systemImage: expanded ? "chevron.down" : "chevron.right")
                        .font(.appCaption)
                        .foregroundStyle(Theme.Colors.ink2)
                }
                .buttonStyle(.plain)
                Spacer()
                Button {
                    ScreenVideoWindow.shared.show(player: driver.player, aspect: driver.aspect, title: title)
                } label: {
                    Label("Pop out", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.appCaption)
                        .foregroundStyle(Theme.Colors.ink2)
                }
                .buttonStyle(.plain)
                .help("Open the screen recording in its own window, in step with the audio")
            }

            if expanded {
                PlayerSurface(player: driver.player)
                    .aspectRatio(driver.aspect, contentMode: .fit)
                    .frame(maxWidth: .infinity, minHeight: Self.minHeight, maxHeight: Self.maxHeight)
                    .background(Theme.Colors.chip)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.radius))
                    .overlay(alignment: .center) {
                        if let note {
                            Text(note)
                                .font(.appCaption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Theme.Colors.panel.opacity(0.85))
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.radius))
                        }
                    }
            }
        }
        .padding(.horizontal, Theme.Metrics.pad)
        .padding(.vertical, 8)
        .onAppear {
            driver.load(url)
            driver.update(target: time - offset, playing: isPlaying, rate: rate, force: true)
        }
        .onDisappear {
            driver.player.pause()
            ScreenVideoWindow.shared.close()
        }
        .onChange(of: url) { _, newURL in
            driver.load(newURL)
            driver.update(target: time - offset, playing: isPlaying, rate: rate, force: true)
        }
        // Paused: every move is a seek (scrubbing, a clicked line). Playing:
        // the video runs on its own clock, corrected only on real drift.
        .onChange(of: time) { _, newTime in
            driver.update(target: newTime - offset, playing: isPlaying, rate: rate, force: !isPlaying)
        }
        .onChange(of: isPlaying) { _, playing in
            driver.update(target: time - offset, playing: playing, rate: rate, force: true)
        }
        .onChange(of: rate) { _, newRate in
            driver.update(target: time - offset, playing: isPlaying, rate: newRate, force: false)
        }
    }
}

/// Keeps an AVPlayer in step with the audio. One seek at a time: while a seek
/// is in flight the newest wish waits, and playback starts only once the seek
/// lands. (Re-seeking on every audio tick kept the video parked: each seek
/// restarts the player, so it never got to play.)
@MainActor
@Observable
final class VideoDriver {
    /// The video's width / height, once known; the panel takes this shape.
    private(set) var aspect: CGFloat = 16 / 10
    @ObservationIgnored private var sizeObservation: NSKeyValueObservation?
    @ObservationIgnored let player = AVPlayer()
    private static let log = Logger(subsystem: "com.uygar.parrot", category: "screen-player")
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var lastSeek = Date.distantPast
    /// The newest wish that came in while a seek was in flight.
    @ObservationIgnored private var pending: (target: Double, playing: Bool, rate: Float)?

    /// Drift tolerated while playing before the video is pulled back.
    static let maxDrift: Double = 1.0
    /// After a seek, give playback this long before judging drift again.
    static let settle: TimeInterval = 1.5

    init() {
        player.isMuted = true
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = false
    }

    func load(_ url: URL) {
        let item = AVPlayerItem(url: url)
        statusObservation = item.observe(\.status) { item, _ in
            Self.log.log("item status \(item.status.rawValue, privacy: .public) duration \(item.duration.seconds, privacy: .public) error \(item.error?.localizedDescription ?? "none", privacy: .public)")
        }
        sizeObservation = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            guard size.width > 0, size.height > 0 else { return }
            Task { @MainActor in self?.aspect = size.width / size.height }
        }
        player.replaceCurrentItem(with: item)
        Self.log.log("load \(url.lastPathComponent, privacy: .public)")
        seeking = false
        pending = nil
        lastSeek = .distantPast
    }

    func update(target rawTarget: Double, playing: Bool, rate: Float, force: Bool) {
        let target = max(0, rawTarget)
        if seeking {
            pending = (target, playing, rate)
            return
        }
        let current = player.currentTime().seconds
        let drift = current.isFinite ? abs(current - target) : .infinity
        let settled = Date().timeIntervalSince(lastSeek) > Self.settle
        if force || (settled && drift > Self.maxDrift) {
            seek(to: target, playing: playing, rate: rate)
        } else {
            apply(playing: playing && rawTarget >= 0, rate: rate)
        }
    }

    private func seek(to target: Double, playing: Bool, rate: Float) {
        Self.log.log("seek to \(target, privacy: .public) playing \(playing, privacy: .public)")
        seeking = true
        lastSeek = Date()
        player.pause()
        let tolerance = playing ? CMTime(seconds: 0.1, preferredTimescale: 600) : .zero
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Self.log.log("seek landed finished=\(finished, privacy: .public)")
            Task { @MainActor in self?.seekLanded(target: target, playing: playing, rate: rate) }
        }
    }

    private func seekLanded(target: Double, playing: Bool, rate: Float) {
        seeking = false
        guard let next = pending else {
            apply(playing: playing, rate: rate)
            return
        }
        pending = nil
        // A newer position came in mid-seek. Paused, go to it exactly;
        // playing, only if it's really elsewhere.
        if !next.playing || abs(next.target - target) > Self.maxDrift {
            seek(to: next.target, playing: next.playing, rate: next.rate)
        } else {
            apply(playing: next.playing, rate: next.rate)
        }
    }

    private func apply(playing: Bool, rate: Float) {
        if playing, rate > 0 {
            if player.rate != rate {
                Self.log.log("play x\(rate, privacy: .public) at \(self.player.currentTime().seconds, privacy: .public)")
                player.playImmediately(atRate: rate)
            }
        } else if player.rate != 0 {
            player.pause()
        }
    }
}

/// AVPlayerView without its own controls: the audio bar is the one control.
private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        // No Live Text / subject-lifting button over the call.
        view.allowsVideoFrameAnalysis = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

/// The pop-out: the same player in its own resizable window, so the video
/// can be as big as the screen while the meeting page drives it.
@MainActor
final class ScreenVideoWindow {
    static let shared = ScreenVideoWindow()
    private var window: NSWindow?

    func show(player: AVPlayer, aspect: CGFloat, title: String) {
        let window = self.window ?? {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                             backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            self.window = w
            return w
        }()
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.allowsVideoFrameAnalysis = false
        view.player = player
        window.contentView = view
        window.title = "Screen — \(title)"
        let ratio = max(aspect, 0.2)
        let width = min(1280, (NSScreen.main?.visibleFrame.width ?? 1280) * 0.7)
        window.setContentSize(NSSize(width: width, height: width / ratio))
        window.contentAspectRatio = NSSize(width: ratio, height: 1)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }
}
