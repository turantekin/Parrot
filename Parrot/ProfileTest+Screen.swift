import Foundation
import CoreGraphics

/// Screen recording: the recorder's pure rules (the capture itself needs a
/// running, permitted app — try a real call).
extension ProfileTest {
    static func testScreenRecorder() {
        typealias R = ScreenRecorder
        check("screen: an app matches itself", R.matches(callID: "us.zoom.xos", appID: "us.zoom.xos"))
        check("screen: a browser helper matches its browser",
              R.matches(callID: "com.google.Chrome.helper", appID: "com.google.Chrome"))
        check("screen: a shared prefix that isn't a helper doesn't match",
              !R.matches(callID: "com.google.ChromeCanary", appID: "com.google.Chrome"))
        check("screen: empty ids never match", !R.matches(callID: "", appID: "us.zoom.xos"))

        let retina = R.pixelSize(points: CGSize(width: 1512, height: 982), scale: 2)
        check("screen: Retina capped at 1920 wide, aspect kept",
              retina.width == 1920 && abs(Double(retina.height) - 1920 * 982 / 1512) <= 2)
        check("screen: sizes are even", retina.width % 2 == 0 && retina.height % 2 == 0)
        let small = R.pixelSize(points: CGSize(width: 1280, height: 801), scale: 1)
        check("screen: small displays keep their size (rounded to even)", small.width == 1280 && small.height == 800)
        let zero = R.pixelSize(points: .zero, scale: 2)
        check("screen: a zero-size display doesn't crash", zero.width == 2 && zero.height == 2)

        check("screen: ~1 Mbit/s at 1080p", R.bitRate(width: 1920, height: 1080) == 1_036_800)
        check("screen: bit rate has a floor", R.bitRate(width: 2, height: 2) == 300_000)

        func w(_ title: String, _ area: CGFloat, visible: Bool = true) -> R.Candidate { .init(title: title, area: area, visible: visible) }
        check("screen: Meet's window beats a bigger Chrome window",
              R.bestWindow([w("Inbox - Gmail", 2_000_000), w("Meet - abc-defg-hij", 800_000)]) == 1)
        check("screen: Zoom Meeting is a call window", R.bestWindow([w("Notes", 900_000), w("Zoom Meeting", 500_000)]) == 1)
        check("screen: Meet beats bigger meeting notes",
              R.bestWindow([w("Meeting notes - Docs", 2_000_000), w("Meet - abc-defg-hij", 800_000)]) == 1)
        check("screen: several windows and none looks like a call, nothing (never a guess)",
              R.bestWindow([w("Inbox - Gmail", 2_000_000), w("Docs", 2_100_000)]) == nil
              && R.bestWindow([w("Meetup events", 2_000_000), w("Docs", 2_100_000)]) == nil)
        check("screen: the app's only window is the call", R.bestWindow([w("WhatsApp", 300), w("", 900, visible: false)]) == 0)
        check("screen: the call on another desktop, nothing (not the window in front)",
              R.bestWindow([w("Inbox - Gmail", 900), w("Meet - abc-defg-hij", 800, visible: false)]) == nil
              && R.bestWindow([w("Inbox - Gmail", 900), w("Docs", 800, visible: false)]) == nil)
        check("screen: no windows, nothing", R.bestWindow([]) == nil)
        check("screen: inside a pause", R.isPaused(at: 15, ranges: [10, 20]))
        check("screen: before, between and after pauses", !R.isPaused(at: 5, ranges: [10, 20, 30, 40])
              && !R.isPaused(at: 25, ranges: [10, 20, 30, 40]) && !R.isPaused(at: 45, ranges: [10, 20, 30, 40]))
        check("screen: a pause's end is playing again", !R.isPaused(at: 20, ranges: [10, 20]))
        check("screen: an open pause runs to the end", R.isPaused(at: 999, ranges: [10, 20, 30]))
        check("screen: no pauses", !R.isPaused(at: 1, ranges: nil) && !R.isPaused(at: 1, ranges: []))
        check("screen: the button-only choice exists", R.When(rawValue: "manual") == .manual)
        check("screen: camera is the default trigger",
              R.When(rawValue: "") == nil && R.When.camera.rawValue == "camera")
        check("screen: scope defaults to the call app",
              R.Scope(rawValue: "") == nil && R.Scope.callApp.rawValue == "callApp")
    }
}
