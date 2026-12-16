import SwiftUI
import SwiftData

// MARK: - App session

/// Cross-scene state the menu bar needs: ContentView mirrors its selection here
/// so File → Export can act on the selected meeting.
@Observable @MainActor
final class AppSession {
    var selectedMeeting: Meeting?

    /// "Open this meeting at this moment" — from Ask Parrot's citations.
    /// ContentView selects the meeting; MeetingDetailView seeks and clears it.
    struct Jump: Equatable {
        let meetingID: UUID
        let time: TimeInterval?
    }
    var pendingJump: Jump?

    /// Ask Parrot sheet request; `scope` nil = all meetings.
    struct AskRequest: Identifiable, Equatable {
        let id = UUID()
        let scope: UUID?
        let scopeTitle: String?
    }
    var askRequest: AskRequest?

    /// Profile files waiting for the review screen, oldest first.
    var profileReviews: [PendingProfile] = []
    /// Feeds `profileReviews` with AI apps' suggestions.
    @ObservationIgnored let profileInbox = ProfileInboxWatcher()

    /// Audio files opened from outside (Finder's Open With, `open -a Parrot`),
    /// already copied into the sandbox, oldest first. ContentView imports them
    /// one at a time, as soon as no recording or other import holds WhisperKit.
    var openedAudio: [URL] = []
}

extension Notification.Name {
    /// File → Import Audio… asks ContentView to present its file importer.
    static let parrotImportAudio = Notification.Name("parrotImportAudio")
    /// Edit → Find asks the sidebar to focus its search field.
    static let parrotFocusSearch = Notification.Name("parrotFocusSearch")
    /// Help → Report a Bug… opens the report sheet (same as the corner button).
    static let parrotReportBug = Notification.Name("parrotReportBug")
    /// A view asks the Settings window to show one section (see SettingsView.open).
    static let parrotOpenSettingsSection = Notification.Name("parrotOpenSettingsSection")
    /// Posted (object: the meeting's UUID) just before a meeting is deleted,
    /// by any path — the UI drops its selection before the model is gone.
    static let parrotMeetingWillDelete = Notification.Name("parrotMeetingWillDelete")
}

// MARK: - Shared meeting actions

/// Menu-invokable actions on a meeting, shared by the main menu, context menus,
/// and the detail toolbar. Exports write to Downloads and reveal in Finder.
@MainActor
enum MeetingActions {
    nonisolated static let repoURL = "https://github.com/turantekin/Parrot"
    /// The landing page: a scrolling demo, the honest privacy list, and the download.
    nonisolated static let websiteURL = "https://openparrot.app"
    nonisolated static let xURL = "https://x.com/OpenParrotHQ"
    /// X's follow intent: the profile opens with a one-click Follow prompt.
    nonisolated static let xFollowURL = "https://x.com/intent/follow?screen_name=OpenParrotHQ"
    /// A new post with "@OpenParrotHQ " typed in; the rest is theirs to write.
    nonisolated static let xSayHiURL = "https://x.com/intent/tweet?text=%40OpenParrotHQ%20"

    static func exportTXT(_ meeting: Meeting) {
        write(Data(ExportService.exportToTXT(meeting: meeting).utf8), for: meeting, ext: "txt")
    }

    static func exportSRT(_ meeting: Meeting) {
        write(Data(ExportService.exportToSRT(meeting: meeting).utf8), for: meeting, ext: "srt")
    }

    static func exportMarkdown(_ meeting: Meeting) {
        write(Data(ExportService.exportToMarkdown(meeting: meeting).utf8), for: meeting, ext: "md")
    }

    /// The report (not the transcript) as a PDF to share; says so if it can't be made.
    static func exportPDF(_ meeting: Meeting) {
        Task {
            do { write(try await ReportPDF.data(for: meeting), for: meeting, ext: "pdf") } catch { NSAlert(error: error).runModal() }
        }
    }

    /// The screen recording with both sides of the audio, in
    /// Downloads. Re-encoding takes a moment; the toolbar shows "Working…".
    static func exportVideo(_ meeting: Meeting) async throws -> URL {
        let url = try await ScreenVideoExport.export(meeting)
        NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: url.deletingLastPathComponent().path)
        return url
    }

    static func exportVideoShowingErrors(_ meeting: Meeting) {
        Task {
            do { _ = try await exportVideo(meeting) } catch { NSAlert(error: error).runModal() }
        }
    }

    private static func write(_ content: Data, for meeting: Meeting, ext: String) {
        let filename = meeting.title.replacingOccurrences(of: " ", with: "_")
        if let url = try? ExportService.save(content, filename: filename, extension: ext) {
            NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: url.deletingLastPathComponent().path)
        }
    }

    static func audioFileExists(_ meeting: Meeting) -> Bool {
        !meeting.systemAudioPath.isEmpty
            && FileManager.default.fileExists(atPath: meeting.systemAudioPath)
    }

    static func revealAudio(_ meeting: Meeting) {
        NSWorkspace.shared.selectFile(
            meeting.systemAudioPath,
            inFileViewerRootedAtPath: (meeting.systemAudioPath as NSString).deletingLastPathComponent
        )
    }

    static func open(_ urlString: String) {
        if let url = URL(string: urlString) { NSWorkspace.shared.open(url) }
    }

    static func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: NSAttributedString(
                string: "On-device, private meeting recorder.\n\(repoURL)",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
            )
        ])
    }

    /// Re-runs first-run onboarding. ParrotApp's sheet is derived from the
    /// hasCompletedOnboarding key, so clearing it presents the tour right
    /// away — no relaunch. Mode and step go first so the flip lands on them.
    static func showWelcomeTour() {
        UserDefaults.standard.set(OnboardingMode.full.rawValue, forKey: OnboardingMode.defaultsKey)
        UserDefaults.standard.set(OnboardingStep.welcome.rawValue, forKey: OnboardingFlow.stepKey)
        UserDefaults.standard.set(false, forKey: "hasCompletedOnboarding")
    }

    /// The short tour from Home or Settings: Meet Copilot → path → setup → Ready.
    static func showCopilotSetup() {
        UserDefaults.standard.set(OnboardingMode.copilot.rawValue, forKey: OnboardingMode.defaultsKey)
        UserDefaults.standard.set(OnboardingStep.meetCopilot.rawValue, forKey: OnboardingFlow.stepKey)
        UserDefaults.standard.set(false, forKey: "hasCompletedOnboarding")
    }
}

// MARK: - Main menu commands

struct ParrotCommands: Commands {
    let session: AppSession
    let recordingManager: RecordingManager
    let modelContext: ModelContext

    var body: some Commands {
        // Parrot menu: custom About + a path to the next release.
        CommandGroup(replacing: .appInfo) {
            Button("About Parrot") { MeetingActions.showAbout() }
            Button("Check for Updates…") {
                AppUpdater.shared.checkForUpdates()
            }
        }

        // File: the app's objects are recordings — import and export live here.
        CommandGroup(after: .newItem) {
            Button("Import Audio…") {
                NotificationCenter.default.post(name: .parrotImportAudio, object: nil)
            }
            .keyboardShortcut("o")
            .disabled(recordingManager.isRecording)

            Divider()

            Button("Export Transcript (TXT)") {
                session.selectedMeeting.map { MeetingActions.exportTXT($0) }
            }
            .keyboardShortcut("e")
            .disabled(session.selectedMeeting == nil)

            Button("Export Markdown (MD)") {
                session.selectedMeeting.map { MeetingActions.exportMarkdown($0) }
            }
            .disabled(session.selectedMeeting == nil)

            Button("Export Report (PDF)") {
                session.selectedMeeting.map { MeetingActions.exportPDF($0) }
            }
            .disabled(session.selectedMeeting.map(ReportPDF.hasReport) != true)

            Button("Export Subtitles (SRT)") {
                session.selectedMeeting.map { MeetingActions.exportSRT($0) }
            }
            .disabled(session.selectedMeeting == nil)

            Button("Export Video with Audio") {
                session.selectedMeeting.map { MeetingActions.exportVideoShowingErrors($0) }
            }
            .disabled(session.selectedMeeting.map(ScreenVideoExport.hasVideo) != true)
        }

        // Edit: ⌘F focuses the sidebar search; ⌘K asks across meetings.
        CommandGroup(after: .textEditing) {
            Button("Find Meetings") {
                NotificationCenter.default.post(name: .parrotFocusSearch, object: nil)
            }
            .keyboardShortcut("f")

            Button("Ask Parrot…") {
                session.askRequest = AppSession.AskRequest(scope: nil, scopeTitle: nil)
            }
            .keyboardShortcut("k")
        }

        CommandMenu("Recording") {
            Button("Start Recording") {
                Task { @MainActor in
                    do {
                        // Same preflight as the menu bar / dashboard buttons.
                        try await recordingManager.preflightPermissionsAndStart(
                            modelContext: modelContext
                        )
                    } catch {
                        NSApp.activate(ignoringOtherApps: true)
                        let alert = NSAlert()
                        alert.messageText = "Couldn't start recording"
                        alert.informativeText = error.localizedDescription
                        alert.runModal()
                    }
                }
            }
            .keyboardShortcut("r")
            .disabled(recordingManager.isRecording || !recordingManager.transcriptionEngine.isReady)

            Button("Stop Recording") {
                Task { @MainActor in
                    await recordingManager.stopRecording()
                }
            }
            .keyboardShortcut(".")
            .disabled(!recordingManager.isRecording || recordingManager.isStopping)

            Divider()

            // Same combo as the global hotkey RecordingManager registers
            // while recording; when Parrot is in front the hotkey handles the
            // press first, and a second trigger within the merge window is
            // one mark, not two.
            Button("Mark Moment") {
                recordingManager.markMoment()
            }
            .keyboardShortcut("m", modifiers: [.control, .option])
            .disabled(!recordingManager.isRecording || recordingManager.isStopping)

            // Global shortcut too; toggleMute ignores the double press.
            Button(recordingManager.isMuted ? "Unmute Me" : "Mute Me") {
                recordingManager.toggleMute()
            }
            .keyboardShortcut("m", modifiers: [.control, .option, .shift])
            .disabled(!recordingManager.isRecording || recordingManager.isStopping)
        }

        // Help: the bundled Apple Help Book (searchable, offline), plus the
        // same pages on the web and the project links.
        CommandGroup(replacing: .help) {
            Button("Parrot Help") {
                NSApp.showHelp(nil)
            }
            Button("Parrot Help on the Web") {
                MeetingActions.open("https://turantekin.github.io/Parrot/help/")
            }
            Button("Parrot Website") {
                MeetingActions.open(MeetingActions.websiteURL)
            }
            Button("Show Welcome Tour") {
                MeetingActions.showWelcomeTour()
            }
            Divider()
            Button("Parrot on GitHub") {
                MeetingActions.open(MeetingActions.repoURL)
            }
            Button("Parrot on X") {
                MeetingActions.open(MeetingActions.xURL)
            }
            Button("Report a Bug…") {
                NotificationCenter.default.post(name: .parrotReportBug, object: nil)
            }
            Button("Browse Existing Issues") {
                MeetingActions.open("\(MeetingActions.repoURL)/issues")
            }
        }
    }
}

// MARK: - Shared meeting context menu

/// The right-click menu every meeting row gets (sidebar + dashboard):
/// Rename / Export / Show Audio File / Delete, with its own rename alert and
/// delete confirmation so callers only supply selection cleanup.
struct MeetingContextMenu: ViewModifier {
    @Environment(RecordingManager.self) private var recordingManager
    let meeting: Meeting
    /// Runs just before deletion so callers can clear their selection.
    var onDeleted: () -> Void = {}

    @State private var showRename = false
    @State private var renameText = ""
    @State private var confirmDelete = false

    private var isLiveRecording: Bool {
        recordingManager.isRecording && recordingManager.currentMeeting?.id == meeting.id
    }

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button("Rename…") {
                    renameText = meeting.title
                    showRename = true
                }

                Menu("Export") {
                    Button("Transcript (TXT)") { MeetingActions.exportTXT(meeting) }
                    Button("Markdown (MD)") { MeetingActions.exportMarkdown(meeting) }
                    Button("Report (PDF)") { MeetingActions.exportPDF(meeting) }
                        .disabled(!ReportPDF.hasReport(meeting))
                    Button("Subtitles (SRT)") { MeetingActions.exportSRT(meeting) }
                    if ScreenVideoExport.hasVideo(meeting) {
                        Button("Video with Audio") { MeetingActions.exportVideoShowingErrors(meeting) }
                    }
                }
                .disabled(meeting.segments.isEmpty)

                Button("Show Audio File in Finder") { MeetingActions.revealAudio(meeting) }
                    .disabled(!MeetingActions.audioFileExists(meeting))
                if ScreenVideoExport.hasVideo(meeting), let video = meeting.screenVideoPath {
                    Button("Show Screen Recording in Finder") {
                        NSWorkspace.shared.selectFile(video, inFileViewerRootedAtPath: (video as NSString).deletingLastPathComponent)
                    }
                }

                Divider()

                Button("Delete Meeting", role: .destructive) { confirmDelete = true }
                    .disabled(isLiveRecording)
            }
            .alert("Rename Meeting", isPresented: $showRename) {
                TextField("Title", text: $renameText)
                Button("Rename") {
                    let title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !title.isEmpty {
                        meeting.title = title
                        ExportFolder.refreshIfSaved(meeting)
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(
                "Delete \"\(meeting.title)\"?",
                isPresented: $confirmDelete
            ) {
                Button("Delete", role: .destructive) {
                    onDeleted()
                    recordingManager.delete(meeting)
                }
            } message: {
                Text("The recording, transcript, and insights will be permanently removed.")
            }
    }
}

extension View {
    func meetingContextMenu(_ meeting: Meeting, onDeleted: @escaping () -> Void = {}) -> some View {
        modifier(MeetingContextMenu(meeting: meeting, onDeleted: onDeleted))
    }
}
