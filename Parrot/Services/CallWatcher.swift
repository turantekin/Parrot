import AppKit
import UserNotifications

/// What Parrot does when it notices a call starting in another app.
enum AutoRecordMode: String, CaseIterable, Identifiable {
    case off
    /// Default: a notification (and an in-app banner) offers to record.
    case ask
    /// Start recording on its own. Recording people has legal weight, so
    /// this is never the default and Settings says so.
    case auto

    static let defaultsKey = "autoRecordMode"
    var id: String { rawValue }

    static var current: AutoRecordMode {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(AutoRecordMode.init) ?? .ask
    }

    var label: String {
        switch self {
        case .off: "Off"
        case .ask: "Ask me"
        case .auto: "Record automatically"
        }
    }
}

/// Watches for calls (via `CallDetector`), offers to record them, offers to
/// stop when they end, and reminds about calendar meetings. Owns the app's
/// notification actions. Created and started by RecordingManager.prepare.
@MainActor
@Observable
final class CallWatcher: NSObject, UNUserNotificationCenterDelegate {

    /// A detected call waiting for an answer — drives the in-app banner and
    /// the menu-bar item alongside the notification.
    struct Prompt: Equatable {
        enum Kind: Equatable { case start, stop }
        var kind: Kind
        /// Bundle ID of the call app ("us.zoom.xos").
        var appID: String
        var appName: String
        /// The calendar event the call matched, if any.
        var eventTitle: String?
        /// The site the browser's front tab was on when the call started
        /// (normalized, "chatgpt.com"), for "Never for This Site" (#169).
        var site: String? = nil
    }

    private(set) var prompt: Prompt?
    /// Today's next calendar call, for the menu bar. Refreshed with the
    /// reminders, so it's at most 30 s stale.
    private(set) var nextCall: CalendarService.NextCall?

    @ObservationIgnored weak var recordingManager: RecordingManager?
    @ObservationIgnored private var detector = CallDetector()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastReminderCheck = Date.distantPast
    @ObservationIgnored private var lastRetentionCheck = Date.distantPast
    @ObservationIgnored private var remindedEventIDs = Set<String>()
    /// The current recording was started by auto mode, so auto mode may
    /// stop it too. A recording the user started is only ever offered a stop.
    @ObservationIgnored private var autoStarted = false
    @ObservationIgnored private var autoStartInFlight = false
    /// The app auto mode started the current recording for, so its
    /// "Parrot is recording" notification can ignore that app (#158).
    @ObservationIgnored private var autoAppID: String?
    /// The site auto mode started the current recording for (the browser's
    /// front tab), so its notification can ignore that site (#169).
    @ObservationIgnored private var autoSite: String?

    static let ignoredAppsKey = "callDetectIgnoredApps"
    static let ignoredSitesKey = "callDetectIgnoredSites"
    static let pollInterval: TimeInterval = 2

    // Notification identifiers + actions.
    static let startCategory = "PARROT_CALL_START"
    static let stopCategory = "PARROT_CALL_END"
    static let autoCategory = "PARROT_AUTO_STARTED"
    static let startSiteCategory = "PARROT_CALL_START_SITE"
    static let autoSiteCategory = "PARROT_AUTO_STARTED_SITE"
    static let meetingCategory = "PARROT_MEETING_SOON"
    static let recordAction = "PARROT_RECORD"
    static let ignoreAppAction = "PARROT_IGNORE_APP"
    static let stopAction = "PARROT_STOP"
    static let stopIgnoreAction = "PARROT_STOP_IGNORE"
    static let ignoreSiteAction = "PARROT_IGNORE_SITE"
    static let stopIgnoreSiteAction = "PARROT_STOP_IGNORE_SITE"
    static let keepAction = "PARROT_KEEP"
    static let promptID = "parrot-call-prompt"

    // MARK: Lifecycle

    func start() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.startCategory, actions: [
                UNNotificationAction(identifier: Self.recordAction, title: "Record", options: []),
                UNNotificationAction(identifier: Self.ignoreAppAction, title: "Never for This App", options: []),
            ], intentIdentifiers: [], options: [.customDismissAction]),
            // A browser call whose front tab was read (#169): the site can be
            // ignored, not just the whole browser.
            UNNotificationCategory(identifier: Self.startSiteCategory, actions: [
                UNNotificationAction(identifier: Self.recordAction, title: "Record", options: []),
                UNNotificationAction(identifier: Self.ignoreSiteAction, title: "Never for This Site", options: []),
                UNNotificationAction(identifier: Self.ignoreAppAction, title: "Never for This App", options: []),
            ], intentIdentifiers: [], options: [.customDismissAction]),
            UNNotificationCategory(identifier: Self.stopCategory, actions: [
                UNNotificationAction(identifier: Self.stopAction, title: "Stop Recording", options: []),
                UNNotificationAction(identifier: Self.keepAction, title: "Keep Recording", options: []),
            ], intentIdentifiers: [], options: [.customDismissAction]),
            // Auto mode's "Parrot is recording": the only place to say "not
            // this app" when nothing asked first (#158).
            UNNotificationCategory(identifier: Self.autoCategory, actions: [
                UNNotificationAction(identifier: Self.stopAction, title: "Stop Recording", options: []),
                UNNotificationAction(identifier: Self.stopIgnoreAction, title: "Stop, Never for This App", options: []),
            ], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: Self.autoSiteCategory, actions: [
                UNNotificationAction(identifier: Self.stopAction, title: "Stop Recording", options: []),
                UNNotificationAction(identifier: Self.stopIgnoreSiteAction, title: "Stop, Never for This Site", options: []),
                UNNotificationAction(identifier: Self.stopIgnoreAction, title: "Stop, Never for This App", options: []),
            ], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: Self.meetingCategory, actions: [
                UNNotificationAction(identifier: Self.recordAction, title: "Record Now", options: []),
            ], intentIdentifiers: [], options: []),
            // Registered here because this call replaces the whole set.
            UNNotificationCategory(identifier: AppUpdater.readyCategory, actions: [
                UNNotificationAction(identifier: AppUpdater.restartAction, title: "Restart now", options: []),
            ], intentIdentifiers: [], options: []),
        ])
        guard timer == nil else { return }
        let t = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    static var ignoredApps: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: ignoredAppsKey) ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: ignoredAppsKey) }
    }

    /// "Websites to ignore", stored normalized (SiteMatcher.normalizedEntry).
    static var ignoredSites: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: ignoredSitesKey) ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: ignoredSitesKey) }
    }

    // MARK: Polling

    private func tick() {
        guard let manager = recordingManager else { return }
        let mode = AutoRecordMode.current
        let isRecording = manager.isRecording
        // Not while a start is in flight: auto mode sets the flag just before
        // the recording (a few awaits away) actually begins.
        if !isRecording, !manager.isBusy, !autoStartInFlight { autoStarted = false }
        // A stop prompt outlives its recording only until the recording ends,
        // and a start prompt is moot once a recording runs (started from the
        // dashboard, say).
        if !isRecording, prompt?.kind == .stop { clearPrompt() }
        if isRecording, prompt?.kind == .start { clearPrompt() }

        if mode != .off, let reading = MicActivity.snapshot(isRecording: isRecording) {
            let apps = CallDetector.relevantApps(reading, ignored: Self.ignoredApps)
            // The call app let go of the mic before anyone answered: the
            // start offer is stale.
            if apps.isEmpty, prompt?.kind == .start { clearPrompt() }
            if let event = detector.update(now: .now, apps: apps, isRecording: isRecording) {
                handle(event, mode: mode)
            }
        }

        if Date.now.timeIntervalSince(lastReminderCheck) >= 30 {
            lastReminderCheck = .now
            checkCalendarReminders()
            refreshNextCall()
        }
        // Automatic clean-up (Settings → Privacy), at start and hourly.
        if Date.now.timeIntervalSince(lastRetentionCheck) >= 3600, !isRecording {
            lastRetentionCheck = .now
            manager.applyRetention()
        }
    }

    private func handle(_ event: CallDetector.Event, mode: AutoRecordMode) {
        guard let manager = recordingManager else { return }
        switch event {
        case .callStarted(let appID):
            // Can't record yet (model still loading, an import running) —
            // an offer we can't honor is worse than none. Re-arm, so the
            // offer comes once it can be honored, if the call is still on.
            guard manager.transcriptionEngine.isReady, !manager.isBusy else {
                detector.rearm()
                return
            }
            guard BrowserTabReader.browser(for: appID) != nil else {
                offer(appID: appID, site: nil, mode: mode, manager: manager)
                return
            }
            // A browser call: read its front tab first (#169), for "Websites
            // to ignore" and so the offer can say "Never for This Site".
            Task {
                let url = await BrowserTabReader.shared.frontTabURL(appID: appID)
                let host = url.flatMap(SiteMatcher.host(ofURL:))
                if let host, SiteMatcher.matches(host: host, patterns: Self.ignoredSites) {
                    // No rearm: the detector stays quiet until the mic is let
                    // go. The front tab isn't always the tab with the mic.
                    NSLog("Parrot: \(CallDetector.displayName(for: appID)) call skipped, front tab is on ignored site \(host)")
                    return
                }
                // The read took up to a few seconds: re-check what changed.
                let mode = AutoRecordMode.current
                guard mode != .off, !manager.isRecording, detector.activeSince != nil else { return }
                guard manager.transcriptionEngine.isReady, !manager.isBusy else {
                    detector.rearm()
                    return
                }
                offer(appID: appID, site: host.flatMap(SiteMatcher.normalizedEntry), mode: mode, manager: manager)
            }

        case .callEnded:
            guard manager.isRecording, !manager.isStopping else { return }
            if autoStarted {
                autoStarted = false
                Task {
                    await manager.stopRecording()
                    post(id: Self.promptID, title: "Recording stopped",
                         body: "The call ended. Your report is on its way.", category: nil)
                }
            } else {
                prompt = Prompt(kind: .stop, appID: "", appName: "", eventTitle: nil)
                post(id: Self.promptID, title: "Call ended?",
                     body: "Parrot is still recording.", category: Self.stopCategory)
            }
        }
    }

    /// The offer (Ask) or the start (Auto) for a call that counts. `site` is
    /// the browser's front-tab site, when one was read.
    private func offer(appID: String, site: String?, mode: AutoRecordMode, manager: RecordingManager) {
        let name = CallDetector.displayName(for: appID)
        let eventTitle = manager.calendar.isConnected ? manager.calendar.currentEvent()?.title : nil
        if mode == .auto {
            autoStarted = true
            autoStartInFlight = true
            Task {
                let started = await manager.startDetectedCall(appID: appID)
                autoStartInFlight = false
                if started {
                    autoAppID = appID
                    autoSite = site
                    post(id: Self.promptID, title: "Parrot is recording",
                         body: "Your \(eventTitle.map { "“\($0)” " } ?? "")\(name) call is being recorded.",
                         category: site == nil ? Self.autoCategory : Self.autoSiteCategory)
                } else {
                    autoStarted = false
                }
            }
        } else {
            prompt = Prompt(kind: .start, appID: appID, appName: name, eventTitle: eventTitle, site: site)
            post(id: Self.promptID, title: "\(name) call started",
                 body: eventTitle.map { "Record “\($0)” with Parrot?" } ?? "Record it with Parrot?",
                 category: site == nil ? Self.startCategory : Self.startSiteCategory)
        }
    }

    // MARK: Answers (banner, menu bar, notification)

    func acceptPrompt() {
        guard let prompt, let manager = recordingManager else { return }
        clearPrompt()
        switch prompt.kind {
        case .start: Task { _ = await manager.startDetectedCall(appID: prompt.appID) }
        case .stop: Task { await manager.stopRecording() }
        }
    }

    func dismissPrompt() {
        clearPrompt()
    }

    /// The bundle ID to ignore for an app the user picked in Settings.
    /// Nil for anything that isn't an app bundle.
    static func appID(at url: URL) -> String? {
        guard let id = Bundle(url: url)?.bundleIdentifier, !id.isEmpty else { return nil }
        return CallDetector.normalizedAppID(id)
    }

    /// "Never for This App": stop offering for this app (Settings lists and
    /// restores ignored apps).
    func ignorePromptApp() {
        guard let prompt, prompt.kind == .start, prompt.appID != CallDetector.unknownApp else {
            clearPrompt(); return
        }
        Self.ignoredApps.insert(prompt.appID)
        clearPrompt()
    }

    /// "Never for This Site": stop offering while the browser's front tab is
    /// on this site (Settings lists and removes ignored sites).
    func ignorePromptSite() {
        if let prompt, prompt.kind == .start, let site = prompt.site { Self.ignoredSites.insert(site) }
        clearPrompt()
    }

    private func clearPrompt() {
        prompt = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.promptID])
    }

    // MARK: Calendar reminders

    private func checkCalendarReminders() {
        guard let manager = recordingManager, manager.calendar.isConnected,
              UserDefaults.standard.bool(forKey: CalendarService.remindersKey),
              !manager.isRecording else { return }
        let now = Date.now
        let due = CalendarService.dueReminders(
            manager.calendar.events(from: now, to: now.addingTimeInterval(120)),
            now: now, alreadyReminded: remindedEventIDs)
        for event in due {
            remindedEventIDs.insert(event.reminderKey)
            let title = event.title.isEmpty ? "Your meeting" : event.title
            post(id: "parrot-meeting-\(event.id.hashValue)", title: "\(title) starts in a minute",
                 body: AutoRecordMode.current == .off
                    ? "Want Parrot to record it?"
                    : "Parrot will offer to record when the call starts.",
                 category: Self.meetingCategory)
        }
    }

    private func refreshNextCall() {
        var next: CalendarService.NextCall?
        if let calendar = recordingManager?.calendar, calendar.isConnected {
            let now = Date.now
            let day = Calendar.current
            let midnight = day.date(byAdding: .day, value: 1, to: day.startOfDay(for: now)) ?? now
            next = CalendarService.pickNext(calendar.events(from: now, to: midnight), now: now)
        }
        // Only on change: every write would rebuild the menu.
        if next != nextCall { nextCall = next }
    }

    // MARK: Notifications

    private func post(id: String, title: String, body: String, category: String?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let category { content.categoryIdentifier = category }
        Task {
            let center = UNUserNotificationCenter.current()
            do {
                guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                    // Notifications off: the in-app banner and menu-bar item
                    // still carry the prompt; a dock bounce points at them.
                    NSApp.requestUserAttention(.informationalRequest)
                    return
                }
                try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            } catch {
                NSLog("Parrot: call notification failed, \(error.localizedDescription)")
            }
        }
    }

    // Show banners even while Parrot is in front (the default hides them).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        let category = response.notification.request.content.categoryIdentifier
        Task { @MainActor in
            self.route(action: action, category: category)
            completionHandler()
        }
    }

    private func route(action: String, category: String) {
        switch action {
        case AppUpdater.restartAction:
            AppUpdater.shared.restartNow()
        case Self.recordAction:
            if prompt?.kind == .start {
                acceptPrompt()
            } else if let manager = recordingManager, !manager.isRecording {
                // "Record Now" from a meeting reminder: no detected app yet.
                Task { _ = await manager.startDetectedCall(appID: nil) }
            }
        case Self.ignoreAppAction:
            ignorePromptApp()
        case Self.ignoreSiteAction:
            ignorePromptSite()
        case Self.stopAction:
            if let manager = recordingManager, manager.isRecording {
                clearPrompt()
                autoStarted = false
                Task { await manager.stopRecording() }
            }
        case Self.stopIgnoreAction:
            // Stops, never deletes: the recording stays in the list in case
            // it was a real call after all.
            if let app = autoAppID, app != CallDetector.unknownApp { Self.ignoredApps.insert(app) }
            autoAppID = nil
            autoSite = nil
            if let manager = recordingManager, manager.isRecording {
                clearPrompt()
                autoStarted = false
                Task { await manager.stopRecording() }
            }
        case Self.stopIgnoreSiteAction:
            // Like Stop, Never for This App: stops, never deletes.
            if let site = autoSite { Self.ignoredSites.insert(site) }
            autoSite = nil
            if let manager = recordingManager, manager.isRecording {
                clearPrompt()
                autoStarted = false
                Task { await manager.stopRecording() }
            }
        case Self.keepAction, UNNotificationDismissActionIdentifier:
            // Swiping the notification away answers it: "not now" for a
            // start offer, "keep recording" for a stop offer. Only the
            // prompt's own notification category counts.
            if category == Self.startCategory || category == Self.startSiteCategory
                || category == Self.stopCategory { clearPrompt() }
        case UNNotificationDefaultActionIdentifier:
            // Clicking the notification itself: bring Parrot forward, where
            // the banner holds the same question.
            NSApp.activate(ignoringOtherApps: true)
        default:
            break
        }
    }
}

/// The notification permission the call prompts and meeting reminders ride
/// on. Off, they shrink to a Dock bounce the user may never see, so
/// onboarding asks for it and Settings says when it's missing.
enum NotificationAccess {
    enum State: Equatable { case on, off, notAsked }

    static func state() async -> State {
        // A bare binary (CI's `.build/debug/Parrot --help-shots`) has no bundle,
        // and UNUserNotificationCenter.current() throws there, killing the run.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return .on }
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: return .on
        case .notDetermined: return .notAsked
        default: return .off
        }
    }

    /// Asks once. After a "Don't Allow" (or Allow switched off in System
    /// Settings) macOS won't ask again, so this opens the Notifications pane.
    @MainActor
    static func turnOn() async -> State {
        if await state() == .off {
            openSettings()
            return .off
        }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        return await state()
    }

    static func openSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)")!)
    }

    /// Settings warns when something that needs notifications is on.
    static func needsWarning(_ state: State, mode: AutoRecordMode, reminders: Bool) -> Bool {
        state != .on && (mode != .off || reminders)
    }
}
