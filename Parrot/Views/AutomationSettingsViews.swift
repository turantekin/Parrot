import SwiftUI
import UniformTypeIdentifiers

// Settings → General "Startup", Settings → Recording "Call detection" and
// "Calendar". Shared with onboarding's "Make it automatic" step.

/// "Open Parrot at login" — the system login item, read back from macOS so
/// the switch never disagrees with System Settings.
struct LoginItemRow: View {
    var first = false
    @State private var state = LoginItem.state
    @State private var error: String?

    var body: some View {
        SettingsToggleRow(
            title: "Open Parrot at login",
            detail: "Starts quietly in the menu bar when you log in, with no window, so it can offer to record your first call of the day. Listed in System Settings → General → Login Items.",
            first: first,
            isOn: Binding(
                get: { state == .on || state == .needsApproval },
                set: { newValue in
                    let result = LoginItem.set(newValue)
                    state = result.state
                    error = result.error
                }
            )
        )
        .disabled(state == .unavailable)
        .onAppear { state = LoginItem.state }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state = LoginItem.state
        }

        if state == .needsApproval {
            SettingsLabeledRow(title: "Needs your OK", detail: "macOS wants you to allow Parrot in Login Items.") {
                Button("Open Login Items") { LoginItem.openSystemSettings() }
            }
        } else if state == .unavailable {
            SettingsRow { Hint("Available once Parrot runs from the Applications folder.") }
        } else if let error {
            SettingsRow { Hint("Couldn't change it: \(error)") }
        }
    }
}

/// Off / Ask me / Record automatically, plus the apps the user told us to
/// leave alone.
struct CallDetectionCard: View {
    @AppStorage(AutoRecordMode.defaultsKey) private var modeRaw = AutoRecordMode.ask.rawValue
    @State private var ignored: [String] = CallWatcher.ignoredApps.sorted()
    @AppStorage(CalendarService.remindersKey) private var reminders = false
    @State private var notifications: NotificationAccess.State = .on
    @State private var ignoredSites: [String] = CallWatcher.ignoredSites.sorted()
    @State private var siteDraft = ""
    @State private var siteDraftInvalid = false
    @State private var browserAccess: BrowserTabReader.Access = .notRunning
    @State private var granting = false

    var body: some View {
        SettingsCard(title: "Call Detection",
                     blurb: "When Zoom, Meet, Teams or any app starts using your microphone, Parrot notices the call. It only sees that the mic is in use, never the audio.") {
            SettingsBlockRow(title: "When a call starts", first: true) {
                Picker("", selection: $modeRaw) {
                    ForEach(AutoRecordMode.allCases) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 380)
            }
            SettingsRow {
                Hint(detail)
            }
            if NotificationAccess.needsWarning(notifications, mode: AutoRecordMode(rawValue: modeRaw) ?? .ask,
                                               reminders: reminders) {
                SettingsLabeledRow(title: "Notifications are off",
                                   detail: "Parrot can't ask to record a call or remind you of a meeting. It only bounces its Dock icon.") {
                    Button(notifications == .notAsked ? "Turn On" : "Open Settings") {
                        Task { notifications = await NotificationAccess.turnOn() }
                    }
                }
            }
            SettingsBlockRow(title: "Apps to ignore",
                             detail: "Parrot never treats these as calls. Add dictation or voice apps that use the mic.") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(ignored, id: \.self) { app in
                        HStack {
                            Text(CallDetector.displayName(for: app))
                                .font(Theme.Typography.body)
                            Spacer()
                            Button("Remove") {
                                CallWatcher.ignoredApps.remove(app)
                                ignored = CallWatcher.ignoredApps.sorted()
                            }
                            .controlSize(.small)
                        }
                    }
                    Button("Add App…") { pickAppToIgnore() }
                        .controlSize(.small)
                }
            }
            SettingsBlockRow(title: "Websites to ignore",
                             detail: "When a call starts in a browser, Parrot skips it if the front tab is on one of these sites, like chatgpt.com for voice chats. Works in Safari, Chrome, Edge, Brave and Arc, not Firefox.") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(ignoredSites, id: \.self) { site in
                        HStack {
                            Text(site)
                                .font(Theme.Typography.body)
                            Spacer()
                            Button("Remove") {
                                CallWatcher.ignoredSites.remove(site)
                                ignoredSites = CallWatcher.ignoredSites.sorted()
                            }
                            .controlSize(.small)
                        }
                    }
                    HStack {
                        TextField("", text: $siteDraft, prompt: Text("chatgpt.com"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: Theme.Metrics.siteField)
                            .onSubmit(addSite)
                        Button("Add Site", action: addSite)
                            .controlSize(.small)
                            .disabled(siteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if siteDraftInvalid {
                        Hint("Type a website like chatgpt.com.")
                    }
                }
            }
            SettingsLabeledRow(title: browserAccessTitle, detail: browserAccessDetail) {
                switch browserAccess {
                case .notAsked:
                    Button(granting ? "Asking…" : "Grant Access") { grantBrowserAccess() }
                        .disabled(granting)
                case .denied:
                    Button("Open Privacy Settings") { PermissionFlow.openSettings(pane: "Privacy_Automation") }
                case .granted, .notRunning:
                    EmptyView()
                }
            }
        }
        .onAppear {
            ignored = CallWatcher.ignoredApps.sorted()
            ignoredSites = CallWatcher.ignoredSites.sorted()
        }
        .task {
            notifications = await NotificationAccess.state()
            browserAccess = await BrowserTabReader.shared.overallAccess()
        }
        // Back from System Settings: pick up the new switch.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task {
                notifications = await NotificationAccess.state()
                browserAccess = await BrowserTabReader.shared.overallAccess()
            }
        }
    }

    /// Any .app works, so a dictation tool we don't know yet can be ignored
    /// before it ever triggers a recording (#158).
    private func pickAppToIgnore() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "Ignore"
        guard panel.runModal() == .OK, let url = panel.url,
              let app = CallWatcher.appID(at: url) else { return }
        CallWatcher.ignoredApps.insert(app)
        ignored = CallWatcher.ignoredApps.sorted()
    }

    /// Add / Return: pasted URLs and "www." are cleaned up; anything that
    /// can't be a site (no dot, spaces) is refused with a hint (#169).
    private func addSite() {
        guard let site = SiteMatcher.normalizedEntry(siteDraft) else {
            siteDraftInvalid = true
            return
        }
        CallWatcher.ignoredSites.insert(site)
        ignoredSites = CallWatcher.ignoredSites.sorted()
        siteDraft = ""
        siteDraftInvalid = false
    }

    /// macOS asks once per browser; only from here, never during a call.
    private func grantBrowserAccess() {
        granting = true
        Task {
            browserAccess = await BrowserTabReader.shared.requestAccess()
            granting = false
        }
    }

    private var browserAccessTitle: String {
        switch browserAccess {
        case .granted: return "Browser access on"
        case .notAsked: return "Browser access needed"
        case .denied: return "Browser access off"
        case .notRunning: return "Browser access"
        }
    }

    private var browserAccessDetail: String {
        switch browserAccess {
        case .granted:
            return "Parrot can read the front tab's address in your open browsers. It does so only when a call starts."
        case .notAsked:
            return "To see which site a call is on, Parrot needs your OK to read the browser's front tab. macOS asks once per browser."
        case .denied:
            return "Allow Parrot for your browsers under Privacy & Security → Automation, then come back. Until then every browser call counts."
        case .notRunning:
            return "Open your browser to check or grant access."
        }
    }

    private var detail: String {
        switch AutoRecordMode(rawValue: modeRaw) ?? .ask {
        case .off:
            return "Parrot won't watch for calls. Start recordings yourself."
        case .ask:
            return "A notification asks whether to record, and offers to stop when the call ends. Nothing records until you say so."
        case .auto:
            return "Parrot starts recording by itself and stops when the call ends. Recording laws differ by place; many require telling everyone on the call. That's on you in this mode."
        }
    }
}

/// Connect / disconnect the Mac's calendars, and what the calendar may do.
struct CalendarCard: View {
    @Environment(RecordingManager.self) private var recordingManager
    @AppStorage(CalendarService.enabledKey) private var enabled = false
    @AppStorage(CalendarService.useDetailsKey) private var useDetails = false
    @AppStorage(CalendarService.remindersKey) private var reminders = false
    @State private var connecting = false
    @State private var choices: [CalendarService.Choice] = []
    @State private var excluded: Set<String> = []

    private var calendar: CalendarService { recordingManager.calendar }

    private struct Account: Identifiable {
        var name: String
        var calendars: [CalendarService.Choice]
        var id: String { name }
    }

    /// The Mac's calendars by account, in the order the picker shows them.
    private var accounts: [Account] {
        Dictionary(grouping: choices, by: \.account)
            .map { Account(name: $0.key, calendars: $0.value) }
            .sorted { $0.name < $1.name }
    }

    private func reloadChoices() {
        choices = calendar.calendarChoices()
        excluded = calendar.excluded
    }

    var body: some View {
        SettingsCard(title: "Calendar",
                     blurb: "Names each meeting after its calendar event and knows who's invited. Uses the calendars already on your Mac (iCloud, Google, Outlook). Read-only, and nothing leaves your Mac.") {
            SettingsLabeledRow(title: statusTitle, detail: statusDetail, first: true) {
                if calendar.isConnected {
                    Button("Disconnect") {
                        calendar.disconnect()
                        enabled = false
                    }
                } else if calendar.access == .denied {
                    Button("Open Privacy Settings") {
                        PermissionFlow.openSettings(pane: "Privacy_Calendars")
                    }
                } else {
                    Button(connecting ? "Connecting…" : "Connect Calendar") {
                        connecting = true
                        Task {
                            await calendar.connect()
                            enabled = calendar.isConnected
                            connecting = false
                        }
                    }
                    .disabled(connecting)
                }
            }
            if calendar.isConnected {
                SettingsToggleRow(
                    title: "Brief the Assistant from the invite",
                    detail: "The live Assistant reads the event's title, guests and notes. When it runs on a cloud AI (Claude or a custom server), that text is sent there, like the transcript is.",
                    isOn: $useDetails
                )
                SettingsToggleRow(
                    title: "Remind me before meetings",
                    detail: "A notification a minute before a meeting with guests or a video link starts.",
                    isOn: $reminders
                )
                if !choices.isEmpty {
                    SettingsBlockRow(
                        title: "Calendars Parrot reads",
                        detail: "Untick a calendar to leave its events out, like a shared team calendar or events found in Mail. Invites you haven't answered are always left out."
                    ) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(accounts) { account in
                                Text(account.name.isEmpty ? "On this Mac" : account.name)
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(Theme.Colors.ink3)
                                ForEach(account.calendars) { choice in
                                    Toggle(isOn: Binding(
                                        get: { !excluded.contains(choice.id) },
                                        set: { reads in
                                            calendar.setReads(choice.id, reads)
                                            excluded = calendar.excluded
                                        }
                                    )) {
                                        HStack(spacing: 6) {
                                            Circle()
                                                .fill(choice.color.map { Color(cgColor: $0) } ?? Theme.Colors.ink3)
                                                .frame(width: Theme.Metrics.calendarDot, height: Theme.Metrics.calendarDot)
                                            Text(choice.title).font(Theme.Typography.body)
                                        }
                                    }
                                    .toggleStyle(.checkbox)
                                }
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            calendar.refreshAccess()
            reloadChoices()
        }
        .onChange(of: calendar.isConnected) { reloadChoices() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            calendar.refreshAccess()
        }
    }

    private var statusTitle: String {
        if calendar.isConnected { return "Connected" }
        return calendar.access == .denied ? "No access" : "Not connected"
    }

    private var statusDetail: String {
        if calendar.isConnected { return "Meetings take their event's name and guest list." }
        if calendar.access == .denied {
            return "Allow Parrot under Privacy & Security → Calendars, then come back."
        }
        return "macOS will ask once for permission to read your calendars."
    }
}

// MARK: - Detected-call banner

/// The in-window twin of the "call started / call ended" notification — so
/// the question still reaches someone with notifications turned off.
struct CallPromptBanner: View {
    let prompt: CallWatcher.Prompt
    let onAccept: () -> Void
    let onDismiss: () -> Void
    var onIgnoreApp: (() -> Void)?
    var onIgnoreSite: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: prompt.kind == .start ? "phone.arrow.up.right" : "phone.down")
                .foregroundStyle(Theme.Colors.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Colors.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.Colors.ink2)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(prompt.kind == .start ? "Record" : "Stop", action: onAccept)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            Menu {
                Button(prompt.kind == .start ? "Not Now" : "Keep Recording", action: onDismiss)
                if let onIgnoreSite, prompt.kind == .start, let site = prompt.site {
                    Button("Never for \(site)", action: onIgnoreSite)
                }
                if let onIgnoreApp, prompt.kind == .start, prompt.appID != CallDetector.unknownApp {
                    Button("Never for \(prompt.appName)", action: onIgnoreApp)
                }
            } label: {
                Image(systemName: "xmark")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, Theme.Metrics.popoverPad)
        .padding(.vertical, Theme.Metrics.bannerInsetV)
        .frame(maxWidth: 420, alignment: .leading)
        .background(Theme.Colors.panel, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.Colors.line))
    }

    private var title: String {
        switch prompt.kind {
        case .start: return "\(prompt.appName) call started"
        case .stop: return "Call ended?"
        }
    }

    private var subtitle: String {
        switch prompt.kind {
        case .start: return prompt.eventTitle.map { "Record “\($0)”?" } ?? "Record it with Parrot?"
        case .stop: return "Parrot is still recording."
        }
    }
}
