import AppKit
import CoreServices

/// Reads the address of the front tab in the browser that holds the mic, so
/// "Websites to ignore" (#169) can skip a ChatGPT voice chat in Chrome while
/// a Meet call in Chrome still counts. AppleScript over Apple Events: needs
/// the Automation permission per browser, which is only ever asked for from
/// Settings ("Grant Access"), never mid-call. Every failure (no permission,
/// Firefox, timeout, no window) returns nil: the call is treated as a call.
@MainActor
final class BrowserTabReader {
    static let shared = BrowserTabReader()

    enum Access: Equatable { case granted, notAsked, denied, notRunning }

    /// Browsers whose front tab can be read, and the noun their AppleScript
    /// dictionary uses for it. Keep in sync with project.yml's
    /// temporary-exception.apple-events list.
    nonisolated static let browsers: [(bundleID: String, tab: String)] = [
        ("com.google.Chrome", "active tab"),
        ("com.microsoft.edgemac", "active tab"),
        ("com.brave.Browser", "active tab"),
        ("company.thebrowser.Browser", "active tab"),
        ("com.apple.Safari", "current tab"),
    ]

    /// Hard cap on one read, above the script's own 2 s Apple Event timeout,
    /// for a browser so hung it can't even answer that.
    nonisolated static let timeout: TimeInterval = 3

    /// One read at a time: NSAppleScript is not safe to run concurrently.
    private let queue = DispatchQueue(label: "com.uygar.parrot.browser-tab", qos: .userInitiated)

    // MARK: Pure (harness-tested)

    /// The readable browser for a detected app ID (already folded by
    /// CallDetector.normalizedAppID), compared case-insensitively. Nil for
    /// Firefox and every non-browser.
    nonisolated static func browser(for appID: String) -> (bundleID: String, tab: String)? {
        browsers.first { $0.bundleID.lowercased() == appID.lowercased() }
    }

    /// The AppleScript that returns the front tab's URL ("" with no window).
    nonisolated static func script(bundleID: String, tab: String) -> String {
        """
        with timeout of 2 seconds
            tell application id "\(bundleID)"
                if (count of windows) is 0 then return ""
                return URL of \(tab) of front window
            end tell
        end timeout
        """
    }

    /// AEDeterminePermissionToAutomateTarget's answer, as Settings shows it.
    /// Anything unexpected reads as denied: fail open, never prompt.
    nonisolated static func access(forStatus status: OSStatus) -> Access {
        switch Int(status) {
        case Int(noErr): return .granted
        case errAEEventWouldRequireUserConsent: return .notAsked
        case procNotFound: return .notRunning
        default: return .denied
        }
    }

    /// Offer Grant Access until all running browsers have been asked.
    /// Then direct any remaining denials to Privacy Settings.
    nonisolated static func combined(_ states: [Access]) -> Access {
        let running = states.filter { $0 != .notRunning }
        if running.isEmpty { return .notRunning }
        if running.contains(.notAsked) { return .notAsked }
        if running.contains(.denied) { return .denied }
        return .granted
    }

    // MARK: Reading

    /// The front tab's URL in the browser `appID` names, or nil (fail open).
    /// Never asks for permission and never launches a browser.
    func frontTabURL(appID: String) async -> String? {
        guard let browser = Self.browser(for: appID), Self.isRunning(browser.bundleID) else { return nil }
        // Every WebKit app reads as Safari (CallDetector.normalizedAppID), so
        // a Safari web app or Technology Preview could hold the mic while an
        // unrelated Safari tab sits in front. Only trust Safari when it is
        // the frontmost app.
        if browser.bundleID == "com.apple.Safari",
           NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.Safari" { return nil }
        guard await access(for: browser.bundleID, ask: false) == .granted else { return nil }
        let source = Self.script(bundleID: browser.bundleID, tab: browser.tab)
        let url: String? = await run(fallback: nil) {
            var error: NSDictionary?
            let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
            if let error {
                NSLog("Parrot: browser tab read failed, error %@", "\(error[NSAppleScript.errorNumber] ?? "?")")
            }
            return result?.stringValue
        }
        guard let url, !url.isEmpty else { return nil }
        return url
    }

    // MARK: Permission

    /// Whether Parrot may script this browser. With `ask`, macOS shows its
    /// one-time Automation prompt (Settings' Grant Access only).
    func access(for bundleID: String, ask: Bool) async -> Access {
        guard Self.isRunning(bundleID) else { return .notRunning }
        let work: () -> Access = {
            let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
            guard let desc = target.aeDesc else { return .denied }
            return Self.access(forStatus: AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, ask))
        }
        // The prompt waits for the user: never on the read queue, never timed out.
        if ask {
            return await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: work()) }
            }
        }
        return await run(fallback: .denied, work)
    }

    /// Settings' status line: all running supported browsers together.
    func overallAccess() async -> Access {
        var states: [Access] = []
        for browser in Self.browsers { states.append(await access(for: browser.bundleID, ask: false)) }
        return Self.combined(states)
    }

    /// Settings' Grant Access: asks each running browser that hasn't been
    /// asked yet, one prompt at a time.
    func requestAccess() async -> Access {
        for browser in Self.browsers where await access(for: browser.bundleID, ask: false) == .notAsked {
            _ = await access(for: browser.bundleID, ask: true)
        }
        return await overallAccess()
    }

    nonisolated static func isRunning(_ bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    // MARK: Queue with a timeout

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    /// Runs `work` on the read queue; `fallback` if it takes longer than
    /// `timeout` (the work still finishes in the background, unused).
    private func run<T>(fallback: T, _ work: @escaping () -> T) async -> T {
        let queue = self.queue
        return await withCheckedContinuation { cont in
            let once = Once()
            queue.async {
                let value = work()
                if once.claim() { cont.resume(returning: value) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.timeout) {
                if once.claim() { cont.resume(returning: fallback) }
            }
        }
    }
}
