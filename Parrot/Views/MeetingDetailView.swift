import SwiftUI
import AVFoundation
import AppKit

/// Which pane of the post-meeting report is showing.
enum ReportTab: String, CaseIterable, Identifiable {
    case report = "Report"
    case transcript = "Transcript"
    case insights = "Insights"
    case notes = "Notes"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .report: "doc.text"
        case .transcript: "text.bubble"
        case .insights: "sparkles"
        case .notes: "square.and.pencil"
        }
    }
}

struct MeetingDetailView: View {
    let meeting: Meeting
    @Environment(RecordingManager.self) private var recordingManager
    @Environment(AppSession.self) private var appSession
    @Environment(\.modelContext) private var modelContext
    @AppStorage("rememberVoices") private var rememberVoices = false
    /// Parent clears the selection and performs the actual delete — this view
    /// must be gone before the model object is.
    var onDelete: (() -> Void)? = nil
    @State private var confirmingDelete = false
    @State private var editingTitle = false
    @State private var titleText = ""
    @State private var audioPlayer: AVAudioPlayer?      // system audio ("Them")
    @State private var micPlayer: AVAudioPlayer?        // mic audio ("Me")
    @State private var isPlaying = false
    @State private var playbackTime: TimeInterval = 0
    @State private var isScrubbing = false              // slider drag in progress
    @State private var playbackSpeed: Float = 1.0
    @State private var playbackTimer: Timer?
    /// The key moment whose Play started the audio; nil once it stops or moves.
    @State private var playingMoment: Int?
    @State private var activeSegmentID: UUID?
    @State private var sortedLines = SortedLines()
    @State private var tab: ReportTab = .report
    @State private var themNameText = ""
    @State private var showCostBreakdown = false
    @State private var cardNamingLabel: String?
    @State private var clipStopTask: Task<Void, Never>?
    @State private var playingClip = false
    /// The mic track's volume right now: 1, `PlaybackMix.ducked`, or 0 in a voice clip.
    @State private var micLevel: Float = 1
    /// The line a pending "delete everything after this" is anchored to.
    @State private var truncateAnchor: TranscriptSegment?
    /// Share-menu actions: one at a time, with an outcome message.
    @State private var actionRunning = false
    @State private var actionMessage: String?
    /// A Share action's success ("Saved to your folder."): a short note that
    /// fades, not a box to dismiss. Errors still use `actionMessage`.
    @State private var actionNote: String?
    /// Write report (#107) is running for this meeting.
    @State private var writingReport = false
    @State private var showPrivacyLedger = false
    /// The transcript as a receipts index — cached, not rebuilt on every
    /// playback tick (the timer re-renders this view ten times a second).
    @State private var receiptIndex = ReceiptIndex.empty
    /// The report's timing nudges, replayed from the transcript; nil until done.
    @State private var toneTiming: [Nudge]?
    /// A transcript line to bring into view once the Transcript tab shows.
    @State private var scrollRequest: UUID?
    @State private var renamingBookmark: Bookmark?
    @State private var showRewrite = false
    @State private var bookmarkLabelText = ""

    var body: some View {
        VStack(spacing: 0) {
            // First pick of the height, so the About wraps in full; the tab
            // below scrolls with whatever is left.
            meetingHeader
                .layoutPriority(1)

            // An import starts over from the whole file: nothing is missing.
            if meeting.wasRecovered, meeting.importedAt == nil { recoveredBanner }

            Divider()

            // Audio player bar — persists above the tabs (drives transcript +
            // insight seeking). Needs a real audio file: a recovered call whose .caf
            // couldn't be finalized has its path cleared, so hide the dead control.
            if meeting.status == .done || meeting.status == .processing, audioMissing {
                missingAudioNote
                Divider()
            } else if meeting.status == .done || meeting.status == .processing,
               meeting.systemAudioPath.nilIfEmpty != nil {
                audioPlayerBar
                Divider()
                // The call's screen recording, following the player bar.
                if let video = meeting.screenVideoPath?.nilIfEmpty {
                    ScreenVideoPanel(url: URL(fileURLWithPath: video), offset: meeting.screenVideoOffset ?? 0,
                                     time: playbackTime, isPlaying: isPlaying, rate: playbackSpeed,
                                     title: meeting.title, pauses: meeting.screenPauseRanges)
                        .layoutPriority(1)
                    Divider()
                }
            }

            // Above the tabs on purpose: the app opens meetings on the Report
            // tab, and a confirm card hidden behind the Transcript tab was
            // simply never seen (first user test, 2026-08-04).
            if nameVoicesCardVisible {
                nameVoicesCard
                    .padding(.bottom, 4)
            }

            // Tabs — each gets the full pane with a single scroll, instead of the
            // old stack of fixed-height mini-scrollers.
            Picker("View", selection: $tab) {
                ForEach(ReportTab.allCases) { t in
                    Label(t.rawValue, systemImage: t.icon).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 380)
            .padding(.horizontal)
            .padding(.vertical, 8)

            Divider()

            Group {
                switch tab {
                case .report: reportTab
                case .transcript: transcriptTab
                case .insights: insightsTab
                case .notes: notesTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.Colors.canvas)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            titleText = meeting.title
            themNameText = meeting.themName ?? ""
            prepareAudioPlayer()
            consumeJump()
        }
        // On open, and again when processing finishes or Write report lands:
        // one label per person (names given before merging existed, or while
        // the call processed), then the About older meetings lack.
        .task(id: "\(meeting.status.rawValue) \(meeting.summary != nil)") {
            if meeting.status == .done, meeting.mergeSameNamedSpeakers() { try? modelContext.save() }
            await recordingManager.writeAboutIfMissing(meeting)
        }
        .onChange(of: appSession.pendingJump) { consumeJump() }
        // Lines land while a meeting processes, and naming a voice changes
        // the speaker the receipts quote — rebuild on either.
        .task(id: receiptIndexKey) {
            receiptIndex = meeting.receiptIndex
            // A replay of the whole call: off the main thread, once per change of lines.
            let spans = ToneTimeline.spans(sortedLines.of(meeting)), duration = meeting.duration
            let timing = await Task.detached { ToneTimeline.timingNudges(spans, duration: duration) }.value
            if !Task.isCancelled { toneTiming = timing }
        }
        .alert("Rename Bookmark", isPresented: Binding(
            get: { renamingBookmark != nil },
            set: { if !$0 { renamingBookmark = nil } }
        )) {
            TextField("What happened here?", text: $bookmarkLabelText)
            Button("Save") {
                if let mark = renamingBookmark {
                    meeting.renameBookmark(mark.id, to: bookmarkLabelText)
                    try? modelContext.save()
                }
                renamingBookmark = nil
            }
            Button("Cancel", role: .cancel) { renamingBookmark = nil }
        }
        .onDisappear {
            stopPlayback()
            // Renamed voices, moved or trimmed lines: refresh this meeting's
            // Ask Parrot index (a no-op when nothing changed).
            if meeting.status == .done, !meeting.isDeleted {
                let memory = recordingManager.memory
                let m = meeting
                Task { await memory.index(m) }
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button {
                    appSession.askRequest = AppSession.AskRequest(scope: meeting.id, scopeTitle: meeting.title)
                } label: {
                    Label("Ask", systemImage: "sparkles")
                }
                .help("Ask about this call, or all of them")
                .disabled(meeting.status != .done)

                AskClaudeMenu(meeting: meeting)

                Button { showRewrite = true } label: {
                    Label("Rewrite Report…", systemImage: "arrow.triangle.2.circlepath")
                }
                .help("Write this report again with a profile's report")
                .disabled(meeting.status != .done || meeting.segments.isEmpty || recordingManager.isRecording)

                Menu {
                    Button("Export as TXT") { MeetingActions.exportTXT(meeting) }
                    Button("Export as Markdown") { MeetingActions.exportMarkdown(meeting) }
                    Button("Export Report as PDF") { MeetingActions.exportPDF(meeting) }
                        .disabled(!ReportPDF.hasReport(meeting))
                    Button("Export as SRT") { MeetingActions.exportSRT(meeting) }
                    if ScreenVideoExport.hasVideo(meeting) {
                        Button("Export Video with Audio") {
                            runAction {
                                _ = try await MeetingActions.exportVideo(meeting)
                                return "Video saved to Downloads."
                            }
                        }
                    }
                    if ExportFolder.resolve() != nil {
                        Button("Save to My Folder") {
                            runAction { _ = try ExportFolder.write(meeting); return "Saved to your folder." }
                        }
                    }
                    Divider()
                    Button(meeting.followUpEmail == nil ? "Draft Follow-up Email" : "Redraft Follow-up Email") {
                        runAction {
                            try await recordingManager.draftFollowUp(meeting)
                            tab = .report
                            return nil
                        }
                    }
                    .disabled(meeting.status != .done)
                    Button("Add Next Steps to Reminders") {
                        runAction {
                            let n = try await recordingManager.addNextStepsToReminders(meeting)
                            return n == 0 ? "No next steps found in this report."
                                : "Added \(n) reminder\(n == 1 ? "" : "s") to the Parrot list."
                        }
                    }
                    .disabled(meeting.summary == nil && meeting.coaching == nil)
                    if Webhook.validate(UserDefaults.standard.string(forKey: Webhook.urlKey) ?? "") != nil {
                        Button("Send to Webhook") {
                            runAction { try await Webhook.send(meeting); return "Sent to your webhook." }
                        }
                        .disabled(!CloudGate.mayLeaveMac(meeting))
                    }
                } label: {
                    Label(actionRunning ? "Working…" : "Share", systemImage: "square.and.arrow.up")
                }
                .disabled(actionRunning)

                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
        .overlay(alignment: .top) {
            if let actionNote {
                Label(actionNote, systemImage: "checkmark.circle.fill")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.Colors.ink)
                    .padding(.horizontal, Theme.Metrics.popoverPad)
                    .padding(.vertical, Theme.Metrics.bannerInsetV)
                    .background(Theme.Colors.chip, in: Capsule())
                    .padding(.top, Theme.Metrics.bannerInsetV)
                    .transition(.opacity)
            }
        }
        .alert(actionMessage ?? "", isPresented: Binding(
            get: { actionMessage != nil },
            set: { if !$0 { actionMessage = nil } }
        )) {
            Button("OK", role: .cancel) { actionMessage = nil }
        }
        .sheet(isPresented: $showRewrite) { RewriteReportSheet(meeting: meeting) }
        .confirmationDialog("Delete this meeting?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { onDelete?() }
        } message: {
            Text("The recording, transcript, and insights will be permanently removed.")
        }
    }

    // MARK: - Header

    private var meetingHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            if editingTitle {
                TextField("Meeting title", text: $titleText, onCommit: {
                    meeting.title = titleText
                    editingTitle = false
                    ExportFolder.refreshIfSaved(meeting)
                })
                .font(Theme.Typography.title(20))
                .textFieldStyle(.plain)
            } else {
                Text(meeting.title)
                    .font(Theme.Typography.title(20))
                    .foregroundStyle(Theme.Colors.ink)
                    .onTapGesture(count: 2) {
                        titleText = meeting.title  // the AI may have named it since
                        editingTitle = true
                    }
            }

            // No fixedSize: outside the scroll it becomes the window's minimum
            // height, measured one letter wide (thousands of points). The
            // header's layoutPriority keeps it from being cut short instead.
            if !meeting.about.isEmpty {
                Text(meeting.about)
                    .font(Theme.Typography.about)
                    .foregroundStyle(Theme.Colors.ink)
                    .textSelection(.enabled)
            }

            // The user's own note, first lines; the Notes tab has the rest.
            if let note = meeting.notes.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                Button { tab = .notes } label: {
                    Label {
                        Text(note)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "square.and.pencil")
                    }
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(Theme.Colors.ink2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open your notes")
            }

            HStack(spacing: 12) {
                Label(meeting.date.formatted(date: .long, time: .shortened), systemImage: "calendar")
                Label(meeting.formattedDuration, systemImage: "clock")
                let speakers = meeting.speakerCount
                if speakers > 0 {
                    Label("\(speakers) speakers", systemImage: "person.2")
                }
                statusBadge
            }
            .font(Theme.Typography.caption)
            .foregroundStyle(Theme.Colors.ink2)

            // What the AI cost for this call (estimated); old meetings have no data.
            if let usage = meeting.aiUsage {
                aiCostRow(usage)
            }

            privacyRow

            // Name the other party so the transcript/report read naturally.
            HStack(spacing: 6) {
                Image(systemName: "person.crop.circle")
                    .foregroundStyle(Theme.Colors.ink2)
                TextField("Name the other speaker (e.g. Sam)", text: $themNameText) {
                    meeting.themName = themNameText.trimmingCharacters(in: .whitespaces).nilIfEmpty
                }
                .textFieldStyle(.plain)
                .frame(maxWidth: 240)
            }
            .font(Theme.Typography.caption)
        }
        .padding(Theme.Metrics.pad)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "What left this Mac" (from the meeting's own usage record) and the
    /// consent record. Silent for old meetings with neither.
    @ViewBuilder
    private var privacyRow: some View {
        let lines = PrivacyLedger.lines(onDeviceOnly: meeting.onDeviceOnly, usage: meeting.aiUsage)
        if !lines.isEmpty || meeting.consent != nil {
            HStack(spacing: 12) {
                if !lines.isEmpty {
                    Button {
                        showPrivacyLedger.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: meeting.onDeviceOnly ? "lock.shield.fill" : "lock.shield")
                                .foregroundStyle(meeting.onDeviceOnly ? Theme.Colors.good : Theme.Colors.ink2)
                            Text(lines.count == 1 ? lines[0] : "What left this Mac: \(lines.count) things")
                                .foregroundStyle(Theme.Colors.ink2)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showPrivacyLedger, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("What left this Mac")
                                .font(Theme.Typography.sectionLabel)
                            ForEach(lines, id: \.self) { Text("• \($0)").font(Theme.Typography.secondary) }
                            Text("Audio stays on your Mac unless a cloud transcription engine was used. Screen recordings never leave it.")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(Theme.Colors.ink3)
                        }
                        .padding(Theme.Metrics.popoverPad)
                        .frame(width: 340, alignment: .leading)
                    }
                }
                if let consent = meeting.consent {
                    Label(consent.summary.capitalizedFirst, systemImage: "checkmark.shield")
                        .foregroundStyle(Theme.Colors.ink2)
                }
            }
            .font(Theme.Typography.caption)
        }
    }

    /// Runs a Share-menu action, then says how it went (or why it didn't).
    private func runAction(_ work: @escaping () async throws -> String?) {
        actionRunning = true
        Task {
            do {
                if let note = try await work() {
                    withAnimation { actionNote = note }
                    try? await Task.sleep(for: .seconds(3))
                    withAnimation { if actionNote == note { actionNote = nil } }
                }
            } catch {
                actionMessage = error.localizedDescription
            }
            actionRunning = false
        }
    }

    /// The drafted follow-up email with Copy and Open in Mail.
    private func followUpCard(_ draft: String) -> some View {
        let parts = FollowUpEmail.split(draft, fallbackSubject: "Following up: \(meeting.title)")
        return ReportSectionCard(title: "Follow-up email", icon: "envelope", tint: Theme.Colors.accent) {
            VStack(alignment: .leading, spacing: 8) {
                Text(parts.subject)
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Colors.ink)
                    .textSelection(.enabled)
                Text(parts.body)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Colors.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("Subject: \(parts.subject)\n\n\(parts.body)", forType: .string)
                    }
                    Button("Open in Mail") { FollowUpEmail.openInMail(draft, meeting: meeting) }
                    Spacer()
                    Button("Redraft") {
                        runAction { try await recordingManager.draftFollowUp(meeting); return nil }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.Colors.accent)
                }
                .controlSize(.small)
            }
        }
    }

    /// One-line estimated AI cost; click for the per-line breakdown.
    private func aiCostRow(_ usage: AIUsage) -> some View {
        Button {
            showCostBreakdown.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "cpu")
                    .foregroundStyle(Theme.Colors.ink2)
                Text("AI cost ~\(AIUsage.formatUSD(usage.totalUSD))")
                    .fontWeight(.medium)
                    .foregroundStyle(Theme.Colors.ink)
                Text(usage.costBreakdown()
                    .map { "\($0.label) \(AIUsage.formatUSD($0.usd))" }
                    .joined(separator: " · "))
                    .foregroundStyle(Theme.Colors.ink2)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.Colors.ink2)
            }
            .font(Theme.Typography.caption)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showCostBreakdown, arrowEdge: .bottom) {
            costBreakdownPopover(usage)
        }
    }

    private func costBreakdownPopover(_ usage: AIUsage) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("AI cost breakdown")
                .font(Theme.Typography.sectionLabel)
            ForEach(Array(usage.costBreakdown().enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.label)
                            .font(Theme.Typography.secondary)
                        Text(item.detail)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(Theme.Colors.ink2)
                    }
                    Spacer(minLength: 24)
                    Text(AIUsage.formatUSD(item.usd))
                        .font(Theme.Typography.mono(11))
                }
            }
            Divider()
            HStack {
                Text("Total").font(Theme.Typography.secondary.weight(.semibold))
                Spacer()
                Text(AIUsage.formatUSD(usage.totalUSD))
                    .font(Theme.Typography.mono(11, .semibold))
            }
            Text("Estimated from provider list prices — not a bill.")
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Colors.ink2)
        }
        .padding(16)
        .frame(width: 320)
    }

    /// Honest heads-up on a salvaged call: its transcript is intact but the tail
    /// and audio playback may be gone.
    private var recoveredBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.clockwise.circle")
                .font(.appCallout)
            Text("Recovered from an interrupted recording — the last few seconds and audio playback may be missing.")
                .font(Theme.Typography.caption)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Theme.Colors.ink2)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Colors.chip, in: RoundedRectangle(cornerRadius: Theme.Metrics.radius))
        .padding(.horizontal, Theme.Metrics.pad)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch meeting.status {
        case .processing:
            Label("Processing", systemImage: "gearshape.2")
                .foregroundStyle(Theme.Colors.warn)
        case .failed:
            Label("Failed", systemImage: "xmark.circle")
                .foregroundStyle(Theme.Colors.stop)
                .help(meeting.errorMessage ?? "Processing failed")
        default:
            // A recovered call is otherwise `.done`; flag it so it doesn't read as
            // a clean recording.
            if meeting.wasRecovered, meeting.importedAt == nil {
                Label("Recovered", systemImage: "arrow.clockwise.circle")
                    .foregroundStyle(Theme.Colors.ink2)
            } else {
                EmptyView()
            }
        }
    }

    // MARK: - Audio Player

    private var audioPlayerBar: some View {
        HStack(spacing: 12) {
            Button {
                endClip()
                togglePlayback()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.appTitle3)
            }
            .buttonStyle(.plain)

            // Native scrubber — drag anywhere; the seek commits on release using
            // the same call the old tap-to-seek bar used.
            Slider(value: $playbackTime, in: 0...max(meeting.duration, 0.01)) { editing in
                isScrubbing = editing
                if !editing { seekTo(playbackTime) }
            }

            // Time display
            Text("\(formatTime(playbackTime)) / \(formatTime(meeting.duration))")
                .font(Theme.Typography.mono(11))
                .foregroundStyle(Theme.Colors.ink2)
                .frame(width: 100)

            // Speed selector — label hidden: outside a Form, macOS renders it as
            // a squeezed vertical "S p e e d" column; the segments self-describe.
            Picker("Speed", selection: $playbackSpeed) {
                Text("0.5x").tag(Float(0.5))
                Text("1x").tag(Float(1.0))
                Text("1.5x").tag(Float(1.5))
                Text("2x").tag(Float(2.0))
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Playback speed")
            .frame(width: 160)
            .onChange(of: playbackSpeed) { _, newValue in
                audioPlayer?.rate = newValue
                micPlayer?.rate = newValue
            }
        }
        .controlSize(.small)
        .padding(.horizontal, Theme.Metrics.pad)
        .padding(.vertical, 8)
    }

    // MARK: - Report tab (Summary + Coaching)

    private var reportTab: some View {
        ScrollView {
            Group {
                if meeting.summary == nil && meeting.coaching == nil {
                    VStack(alignment: .leading, spacing: 16) {
                        RewritingBanner(meeting: meeting)
                        if meeting.status == .processing || writingReport {
                            reportGeneratingRow("Writing your report…")
                        } else {
                            // Say why, not just that it failed.
                            let reason = meeting.status == .failed ? meeting.errorMessage : nil
                            emptyTabState(reason ?? "No report yet. Write one now, or turn on the Assistant to get one after every call.")
                            if meeting.status == .failed, recordingManager.canTranscribeAgain(meeting) {
                                Button("Transcribe Again") { recordingManager.transcribeAgain(meeting) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(!recordingManager.canImport)
                                    .help("Transcribe the whole file again, on this Mac")
                                    .frame(maxWidth: .infinity)
                            }
                            if !meeting.segments.isEmpty {
                                Button("Write report") {
                                    runAction {
                                        writingReport = true
                                        defer { writingReport = false }
                                        try await recordingManager.writeReport(meeting)
                                        return nil
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(actionRunning)
                                .frame(maxWidth: .infinity)
                            }
                        }
                        // Timing and marks don't need a report either.
                        toneCard
                        // Marks don't need a report to be useful.
                        if !meeting.bookmarks.isEmpty {
                            bookmarksCard
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        RewritingBanner(meeting: meeting)
                        if meeting.previousReport != nil && recordingManager.rewrites[meeting.id] == nil {
                            RewrittenBanner(meeting: meeting)
                        }
                        AIAppsReportTip(meeting: meeting)
                        toneCard
                        ReportContentView(
                            summary: meeting.summary,
                            coaching: meeting.coaching,
                            talkPercentMe: talkPercentMe,
                            receipts: receiptIndex,
                            receiptActions: receiptActions,
                            template: meeting.reportTemplate
                        )
                        // Playback redraws this view ten times a second; the
                        // report only needs to when its text or lines change.
                        .equatable()
                        if !meeting.bookmarks.isEmpty {
                            bookmarksCard
                        }
                        if let draft = meeting.followUpEmail, !draft.isEmpty {
                            followUpCard(draft)
                        }
                        // Summary is in; the coaching pass is still running.
                        if meeting.status == .processing, meeting.coaching == nil,
                           meeting.reportTemplate?.coachingEnabled != false {
                            reportGeneratingRow("Analyzing your coaching report…")
                        }
                    }
                }
            }
            .padding(Theme.Metrics.pad)
            .padding(.bottom, Theme.Metrics.floatingClearance)
            .frame(maxWidth: Theme.Metrics.contentMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Spinner + honest expectation while a report pass runs in the background.
    private func reportGeneratingRow(_ title: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Colors.ink)
                Text("Local models can take a few minutes — it appears here the moment it's ready.")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.Colors.ink2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Colors.canvas, in: RoundedRectangle(cornerRadius: Theme.Metrics.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.Metrics.radius).strokeBorder(Theme.Colors.line))
    }

    /// Me's share of the speaking time, for the talk-balance bar.
    private var talkPercentMe: Int? { meeting.talkPercentMe }

    /// The tone timeline, nil for imported audio (no "Me" track) and until
    /// the timing nudges are replayed.
    private var toneModel: ToneTimeline.Model? {
        guard let toneTiming else { return nil }
        return ToneTimeline.model(duration: meeting.duration, spans: ToneTimeline.spans(sortedLines.of(meeting)),
                                  nudges: ToneTimeline.reportNudges(saved: meeting.nudges, timing: toneTiming),
                                  timeline: meeting.moodTimeline, marks: meeting.bookmarks)
    }

    @ViewBuilder
    private var toneCard: some View {
        if let model = toneModel {
            ToneTimelineCard(model: model, play: (audioPlayer != nil || micPlayer != nil) ? playMoment : nil,
                             playing: playingMoment, stop: { if isPlaying { togglePlayback() } })
                .equatable()
        }
    }

    // MARK: - Receipts + bookmarks

    /// Changes whenever a receipt's quote could: lines landing, a voice
    /// named, or a single line moved to another speaker.
    private var receiptIndexKey: Int {
        var hasher = Hasher()
        hasher.combine(meeting.speakerNamesData)
        hasher.combine(meeting.themName)
        for segment in meeting.segments {
            hasher.combine(segment.id)
            hasher.combine(segment.speakerLabel)
        }
        return hasher.finalize()
    }

    private var receiptActions: ReceiptActions {
        // No audio (a recovered call whose file couldn't be finalized): the
        // line can still be shown, just not played.
        ReceiptActions(play: (audioPlayer != nil || micPlayer != nil) ? playFrom : nil,
                       showInTranscript: { showInTranscript($0, text: $1) })
    }

    /// Ask Parrot sent us here: go to the moment (or the report).
    private func consumeJump() {
        guard let jump = appSession.pendingJump, jump.meetingID == meeting.id else { return }
        appSession.pendingJump = nil
        if let time = jump.time {
            // Links and Ask chips carry whole seconds, but the line shown as
            // "09:42" may start at 582.4: land on that line, not the one before.
            let line = sortedLines.of(meeting).first { $0.startTime >= time && $0.startTime < time + 1 }
            showInTranscript(line?.startTime ?? time)
        } else {
            tab = .report
        }
    }

    private func playFrom(_ time: TimeInterval) {
        endClip()
        seekTo(time)
        if !isPlaying { togglePlayback() }
    }

    private func playMoment(_ moment: ToneTimeline.Moment) {
        playFrom(moment.time)
        playingMoment = moment.number
    }

    private func showInTranscript(_ time: TimeInterval, text: String? = nil) {
        seekTo(time)
        // Both tracks can cut a line at the same instant (a "Me" echo of the
        // other side): the receipt's own words pick the line it quoted.
        if let text, let line = sortedLines.of(meeting).first(where: { $0.startTime == time && $0.text == text }) {
            activeSegmentID = line.id
        }
        tab = .transcript
        scrollRequest = activeSegmentID
    }

    /// "Moments you marked": each bookmark with its time (plays it), label,
    /// and a menu to rename or remove it.
    private var bookmarksCard: some View {
        ReportSectionCard(title: "Moments you marked", icon: "bookmark.fill", tint: Theme.Colors.accent) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(meeting.bookmarks) { mark in
                    bookmarkRow(mark)
                }
            }
        }
    }

    private func bookmarkRow(_ mark: Bookmark) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button {
                playFrom(mark.time)
            } label: {
                Label(Receipts.stamp(mark.time), systemImage: "play.fill")
                    .font(Theme.Typography.receipt)
                    .foregroundStyle(Theme.Colors.accent)
            }
            .buttonStyle(.plain)
            .help("Play this moment")
            Text(mark.label.isEmpty ? "Marked moment" : mark.label)
                .font(Theme.Typography.body)
                .foregroundStyle(mark.label.isEmpty ? Theme.Colors.ink2 : Theme.Colors.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                Button("Show in Transcript") { showInTranscript(mark.time) }
                Button("Rename…") {
                    bookmarkLabelText = mark.label
                    renamingBookmark = mark
                }
                Divider()
                Button("Remove Bookmark", role: .destructive) {
                    meeting.removeBookmark(mark.id)
                    try? modelContext.save()
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(Theme.Colors.ink2)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Bookmark options")
        }
    }

    /// A bookmark between transcript lines, at the moment it was marked.
    private func transcriptBookmarkRow(_ mark: Bookmark) -> some View {
        HStack(spacing: 8) {
            Text(Receipts.stamp(mark.time))
                .font(Theme.Typography.mono(11))
                .foregroundStyle(Theme.Colors.accent)
                .frame(width: 40, alignment: .trailing)
            Label(mark.label.isEmpty ? "You marked this moment" : mark.label,
                  systemImage: "bookmark.fill")
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Colors.accent)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onTapGesture { seekTo(mark.time) }
        .contextMenu {
            Button("Rename…") {
                bookmarkLabelText = mark.label
                renamingBookmark = mark
            }
            Button("Remove Bookmark", role: .destructive) {
                meeting.removeBookmark(mark.id)
                try? modelContext.save()
            }
        }
    }

    // MARK: - Transcript tab

    private var transcriptTab: some View {
        VStack(spacing: 0) {
            if meeting.status == .processing {
                processingView
                Divider()
            }
            if !nameVoicesCardVisible, meeting.status == .done,
               meeting.systemAudioPath.nilIfEmpty != nil, !audioMissing {
                // Re-run on-device speaker detection — fixes old meetings
                // recorded before real diarization, and bad splits after
                // threshold tuning. Lives inside the card when it's shown.
                HStack {
                    Spacer()
                    detectSpeakersButton
                }
                .font(Theme.Typography.caption)
                .padding(.horizontal, Theme.Metrics.pad)
                .padding(.top, 8)
            }
            transcriptList
        }
    }

    // MARK: - Insights tab

    private var insightsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if meeting.insights.isEmpty {
                    emptyTabState("No Assistant insights were captured on this call.")
                } else {
                    ForEach(meeting.sortedInsights) { insight in
                        StoredInsightRow(
                            insight: insight,
                            kindStyle: KindResolver.style(
                                forKey: insight.kindRaw,
                                profile: meeting.profile,
                                snapshot: meeting.snapshotKinds
                            )
                        ) {
                            seekTo(insight.callTime)
                        }
                    }
                }
            }
            .padding(Theme.Metrics.pad)
            .frame(maxWidth: Theme.Metrics.contentMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Notes tab

    private var notesTab: some View {
        @Bindable var meeting = meeting
        return ZStack(alignment: .topLeading) {
            TextEditor(text: $meeting.notes)
                .font(Theme.Typography.body)
                .scrollContentBackground(.hidden)
                .padding(Theme.Metrics.pad)

            if meeting.notes.isEmpty {
                // Offsets track the editor inset plus TextEditor's intrinsic
                // text-container inset (~8pt top, ~6pt leading) so the
                // placeholder sits exactly where typed text starts.
                Text("Notes for this call — type anything worth keeping.")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Colors.ink3)
                    .padding(.top, Theme.Metrics.pad + 8)
                    .padding(.leading, Theme.Metrics.pad + 6)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: Theme.Metrics.contentMaxWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emptyTabState(_ message: String) -> some View {
        Text(message)
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Colors.ink2)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 440)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 40)
    }

    // MARK: - Processing View

    private var processingView: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("Identifying speakers...")
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Colors.ink2)
        }
        .padding(.vertical, 8)
    }

    // MARK: - Transcript List

    private var transcriptList: some View {
        let ordered = sortedLines.of(meeting)
        let items = TranscriptItem.merge(segments: ordered, bookmarks: meeting.bookmarks)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(items) { item in
                        switch item {
                        case .segment(let segment):
                            TranscriptSegmentRow(
                                segment: segment,
                                isActive: segment.id == activeSegmentID,
                                themName: meeting.themName,
                                meeting: meeting,
                                playClip: playClip,
                                onReassign: { segment.speakerLabel = $0 },
                                // A meeting still transcribing is being appended to as
                                // we look at it — offer the cut once it has settled.
                                onTruncate: meeting.status == .done
                                    ? { truncateAnchor = segment } : nil,
                                isLastLine: segment.id == ordered.last?.id,
                                onBookmark: {
                                    meeting.addBookmark(at: segment.startTime, window: 0.05)
                                    try? modelContext.save()
                                }
                            )
                            .id(segment.id)
                            .onTapGesture {
                                seekTo(segment.startTime)
                            }
                        case .bookmark(let mark):
                            transcriptBookmarkRow(mark)
                        }
                    }

                    if let note = meeting.truncationNote {
                        truncationFooter(note)
                    }
                }
                .padding(Theme.Metrics.pad)
            }
            // A receipt's "Show in Transcript" switches tabs, so the list may
            // only now exist — scroll once it has laid out, then clear.
            .task(id: scrollRequest) {
                guard let target = scrollRequest else { return }
                try? await Task.sleep(for: .milliseconds(80))
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(target, anchor: .center)
                }
                scrollRequest = nil
            }
        }
        .confirmationDialog(
            "Delete the rest of this transcript?",
            isPresented: Binding(
                get: { truncateAnchor != nil },
                set: { if !$0 { truncateAnchor = nil } }
            ),
            presenting: truncateAnchor
        ) { anchor in
            Button(truncateButtonTitle(for: anchor), role: .destructive) {
                meeting.truncate(after: anchor, in: modelContext)
                truncateAnchor = nil
            }
        } message: { anchor in
            Text("Everything after \(anchor.formattedTimestamp) is removed from the transcript. The recording is kept, so the audio still plays in full.")
        }
    }

    /// Explains why a transcript stops where it stops. Deliberately quiet —
    /// it is a receipt, not a warning, and it sits below the last kept line.
    private func truncationFooter(_ note: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "scissors")
            Text(note)
            Spacer(minLength: 0)
        }
        .font(Theme.Typography.caption)
        .foregroundStyle(Theme.Colors.ink3)
        // Same horizontal inset the rows use, so the note hangs off the same
        // left edge as the lines it is talking about.
        .padding(.horizontal, 8)
        .padding(.top, 12)
    }

    private func truncateButtonTitle(for anchor: TranscriptSegment) -> String {
        let count = meeting.segments(after: anchor).count
        return count == 1 ? "Delete 1 Line" : "Delete \(count) Lines"
    }

    /// The confirm-first step needs the user's action, so the card has to be
    /// unmissable: accent border + tint, and it stays until every voice is
    /// named (listing only the ones still unnamed) or it's dismissed.
    private var unnamedSpeakerLabels: [String] {
        meeting.otherSpeakerLabels.filter { meeting.speakerNames[$0] == nil }
    }

    private var nameVoicesCardVisible: Bool {
        meeting.status == .done && meeting.otherSpeakerLabels.count >= 2
            && !unnamedSpeakerLabels.isEmpty && !meeting.speakerPromptDismissed
            && !audioMissing  // nothing to listen to yet
    }

    private var detectSpeakersButton: some View {
        Button {
            // Say what it found: a one-to-one call has no card to show.
            runAction {
                try await recordingManager.redetectSpeakers(meeting: meeting)
                return meeting.detectedSpeakersNote
            }
        } label: {
            Label(recordingManager.diarizationEngine.isProcessing
                  ? "Detecting speakers…" : "Detect speakers",
                  systemImage: "person.2.wave.2")
        }
        .disabled(recordingManager.diarizationEngine.isProcessing)
        .help("Figure out who said what, on this Mac. Downloads a 13 MB model on first use.")
    }

    private var nameVoicesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "person.wave.2.fill")
                    .foregroundStyle(Theme.Colors.accent)
                Text("Heard \(meeting.otherSpeakerLabels.count) people besides you — listen and name them")
                    .font(Theme.Typography.body)
                    .fontWeight(.semibold)
                Spacer()
                detectSpeakersButton
                    .font(Theme.Typography.caption)
                Button {
                    meeting.speakerPromptDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.Colors.ink2)
                }
                .buttonStyle(.plain)
                .help("Keep the neutral labels")
            }
            ForEach(unnamedSpeakerLabels, id: \.self) { label in
                HStack(spacing: 10) {
                    Circle()
                        .fill(TranscriptSegmentRow.speakerColors[label.stableHash % TranscriptSegmentRow.speakerColors.count])
                        .frame(width: 8, height: 8)
                    Text(label)
                        .font(Theme.Typography.caption)
                        .fontWeight(.medium)
                        .frame(width: 70, alignment: .leading)
                    if rememberVoices,
                       let embedding = meeting.speakerEmbeddings[label],
                       let match = SpeakerProfileStore.match(embedding, in: modelContext,
                                                             invited: meeting.attendees.map(\.displayName)) {
                        Text("sounds like \(match.name)?")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(Theme.Colors.accent)
                    }
                    if let clip = meeting.longestSegments(for: label, count: 1).first {
                        Button {
                            playClip(start: clip.startTime, end: min(clip.endTime, clip.startTime + 8))
                        } label: {
                            Label("Play", systemImage: "play.fill")
                                .font(Theme.Typography.caption)
                        }
                    }
                    Button("Name…") { cardNamingLabel = label }
                        .font(Theme.Typography.caption)
                        .popover(isPresented: Binding(
                            get: { cardNamingLabel == label },
                            set: { if !$0 { cardNamingLabel = nil } }
                        ), arrowEdge: .bottom) {
                            SpeakerNamePopover(meeting: meeting, label: label, playClip: playClip)
                        }
                    Spacer()
                }
            }
        }
        .padding(12)
        .background(Theme.Colors.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Metrics.radius))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Metrics.radius)
                .strokeBorder(Theme.Colors.accent.opacity(0.4))
        )
        .padding(.horizontal, Theme.Metrics.pad)
        .padding(.top, 8)
    }

    /// Plays just this stretch of the recording — how the naming UI lets the
    /// user hear a voice before deciding who it is.
    private func playClip(start: TimeInterval, end: TimeInterval) {
        clipStopTask?.cancel()
        // Every voice named here is the other side, and they live on the
        // system track alone. The mic under the clip is only the user (often
        // the louder track), which made a clip sound like two people at once.
        playingClip = true
        seekTo(start)
        if !isPlaying { togglePlayback() }
        clipStopTask = Task {
            try? await Task.sleep(for: .seconds(max(1, end - start)))
            guard !Task.isCancelled else { return }
            if isPlaying { togglePlayback() }
            playingClip = false
            updateMicLevel()
        }
    }

    /// Back to the whole conversation: any other play ends a voice clip.
    private func endClip() {
        clipStopTask?.cancel()
        playingClip = false
        updateMicLevel()
    }

    /// Mutes the mic in a voice clip, ducks it while only the other side
    /// talks (see `PlaybackMix`), full volume otherwise.
    private func updateMicLevel() {
        // No system track: the mic's copy of their voice is the only one left.
        let level: Float = playingClip ? 0
            : audioPlayer == nil ? 1
            : PlaybackMix.micVolume(segments: meeting.segments, at: playbackTime)
        guard level != micLevel else { return }
        // A clip mutes at once; otherwise down gently (no click), back up
        // fast so your first word isn't faded in.
        micPlayer?.setVolume(level, fadeDuration: playingClip ? 0 : level < micLevel ? 0.25 : 0.08)
        micLevel = level
    }

    // MARK: - Audio Playback

    /// The meeting points at audio that isn't there: its folder is on a drive
    /// that isn't connected, or the file was moved by hand (#160).
    private var audioMissing: Bool {
        guard let path = meeting.systemAudioPath.nilIfEmpty else { return false }
        return !FileManager.default.fileExists(atPath: path) || audioOffloaded
    }

    /// Archived to iCloud Drive and not downloaded: opening it in the player
    /// would freeze the window until the whole file downloads. Either track.
    private var audioOffloaded: Bool {
        AudioStorage.anyOffloaded([meeting.systemAudioPath, meeting.micAudioPath])
    }

    private var missingAudioNote: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform.slash")
                .foregroundStyle(Theme.Colors.ink2)
            Text(audioOffloaded
                 ? "The audio is downloading from iCloud. Open this meeting again in a moment."
                 : "Audio not available. It may be on a drive that isn't connected.")
                .font(Theme.Typography.secondary)
                .foregroundStyle(Theme.Colors.ink2)
            Spacer()
            Button("Show Folder") {
                let folder = (meeting.systemAudioPath as NSString).deletingLastPathComponent
                let open = FileManager.default.fileExists(atPath: folder) ? folder : AudioStorage.directory().path
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: open)
            }
        }
        .padding(.horizontal, Theme.Metrics.pad)
        .padding(.vertical, 8)
        .task(id: meeting.id) {
            for path in [meeting.systemAudioPath.nilIfEmpty, meeting.micAudioPath?.nilIfEmpty].compactMap({ $0 })
            where AudioStorage.isOffloaded(URL(fileURLWithPath: path)) {
                try? FileManager.default.startDownloadingUbiquitousItem(at: URL(fileURLWithPath: path))
            }
        }
    }

    private func prepareAudioPlayer() {
        guard !audioMissing else { return }
        // Two separate tracks were recorded: system audio ("Them") and the mic
        // ("Me"). Load both so playback contains the full conversation, not just
        // the other side.
        if let path = meeting.systemAudioPath.nilIfEmpty,
           FileManager.default.fileExists(atPath: path) {
            audioPlayer = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
            audioPlayer?.enableRate = true
            audioPlayer?.prepareToPlay()
        }
        if let micPath = meeting.micAudioPath?.nilIfEmpty,
           FileManager.default.fileExists(atPath: micPath) {
            micPlayer = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: micPath))
            micPlayer?.enableRate = true
            micPlayer?.prepareToPlay()
            micLevel = 1
        }
    }

    /// Starts both tracks at the same device-clock instant so they stay in sync.
    private func startSynced() {
        audioPlayer?.rate = playbackSpeed
        micPlayer?.rate = playbackSpeed
        let clock = audioPlayer?.deviceCurrentTime ?? micPlayer?.deviceCurrentTime ?? 0
        let startAt = clock + 0.08
        audioPlayer?.play(atTime: startAt)
        micPlayer?.play(atTime: startAt)
    }

    private func togglePlayback() {
        if isPlaying {
            audioPlayer?.pause()
            micPlayer?.pause()
            playbackTimer?.invalidate()
            playingMoment = nil
        } else {
            startSynced()
            playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
                // Don't fight the user's drag — the slider owns playbackTime
                // until the scrub commits.
                if isScrubbing { return }
                // AVAudioPlayer goes silent at end-of-track without a callback
                // here — detect it, or the timer runs forever and the button
                // stays stuck on pause.
                if audioPlayer?.isPlaying != true && micPlayer?.isPlaying != true {
                    stopPlayback()
                    playbackTime = 0
                    followPlayhead()
                    return
                }
                playbackTime = audioPlayer?.currentTime ?? micPlayer?.currentTime ?? 0
                followPlayhead()
            }
        }
        isPlaying.toggle()
    }

    private func stopPlayback() {
        audioPlayer?.stop()
        micPlayer?.stop()
        playbackTimer?.invalidate()
        isPlaying = false
        playingMoment = nil
    }

    private func seekTo(_ time: TimeInterval) {
        playingMoment = nil
        let wasPlaying = isPlaying
        audioPlayer?.pause()
        micPlayer?.pause()
        audioPlayer?.currentTime = min(time, audioPlayer?.duration ?? time)
        micPlayer?.currentTime = min(time, micPlayer?.duration ?? time)
        // Clamp the UI too: an insight callTime past the audio's end must not
        // draw a >100% progress bar.
        let duration = max(audioPlayer?.duration ?? 0, micPlayer?.duration ?? 0)
        playbackTime = duration > 0 ? min(time, duration) : time
        followPlayhead()
        if wasPlaying { startSynced() }
    }

    /// Highlights the line under the playhead and sets the mic level for it.
    private func followPlayhead() {
        activeSegmentID = SortedLines.playing(at: playbackTime, in: sortedLines.of(meeting))?.id
        updateMicLevel()
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let m = Int(seconds) / 60
        let s = Int(seconds) % 60
        return String(format: "%02d:%02d", m, s)
    }

}

/// The meeting's lines in time order, sorted again only when lines are added,
/// removed or replaced (#54). Sorting a two-hour transcript takes ~37 ms, and
/// every click and playback tick used to do it twice. A reference type, so
/// refilling it while the body runs doesn't count as a state change.
final class SortedLines {
    private var key = 0
    private var lines: [TranscriptSegment] = []

    func of(_ meeting: Meeting) -> [TranscriptSegment] {
        let segments = meeting.segments
        // Which lines, in any order: an edit keeps it, polish's swap doesn't.
        var key = segments.count
        for s in segments { key ^= s.id.hashValue }
        if key != self.key || lines.count != segments.count {
            lines = segments.sorted { $0.startTime < $1.startTime }
            self.key = key
        }
        return lines
    }

    /// The line playing at `time`: the last one starting at or before it.
    /// Binary search, since it runs on every playback tick.
    static func playing(at time: TimeInterval, in lines: [TranscriptSegment]) -> TranscriptSegment? {
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].startTime <= time { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : lines[low - 1]
    }
}

/// Playback mix for a call recorded on speakers. The mic track ("Me") also
/// heard the other side through the speakers; the echo canceller shrinks that
/// copy but can't erase it, so at full volume it lands a beat after the clean
/// system track and the call sounds like two streams. While only the other
/// side talks, the mic goes down to `ducked`.
enum PlaybackMix {
    /// -20 dB: the leftover copy sinks under the clean voice, while a laugh or
    /// "mm-hm" the transcript never caught is still faintly there.
    static let ducked: Float = 0.1
    /// Their line keeps the mic down this long after it ends: covers the
    /// echo's tail and the short pauses between their sentences, so the mic
    /// doesn't pump up and down between lines.
    static let hold: TimeInterval = 0.8
    /// Your line brings the mic back this early: line starts run a little
    /// late, and your first word must not be ducked.
    static let lead: TimeInterval = 0.3

    /// Any label but "Me" is the other side: "Them", or "Speaker N" and named
    /// voices after diarization.
    // ponytail: linear scan per 0.1 s tick, fine for thousands of lines; binary-search sorted lines if a call ever gets far longer.
    static func micVolume(segments: [TranscriptSegment], at time: TimeInterval) -> Float {
        var theirs = false
        for s in segments {
            if s.speakerLabel == AudioSource.me.label {
                if s.startTime - lead <= time && time < s.endTime { return 1 }
            } else if s.startTime <= time && time < s.endTime + hold {
                theirs = true
            }
        }
        return theirs ? ducked : 1
    }
}

/// The confirm-first naming popover: play short clips of the voice, then type
/// who it is. Renaming applies to every line from that voice; a wrong grouping
/// becomes audible the moment a clip plays.
struct SpeakerNamePopover: View {
    let meeting: Meeting
    let label: String
    /// Nil during a live recording: playing clips mid-call would bleed into
    /// the capture, and the user is hearing the voice anyway.
    var playClip: ((_ start: TimeInterval, _ end: TimeInterval) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage("rememberVoices") private var rememberVoices = false
    @State private var name = ""
    /// The name the field opened with: until it changes, the list isn't filtered.
    @State private var openedWith = ""
    /// Names from past calls and remembered voices, read once on open.
    @State private var pastNames: [String] = []
    @State private var hovered: SpeakerNameOption?
    /// Typing goes to the field from the start, not to whatever had focus
    /// behind the popover (it was the sidebar search, which then filtered).
    @FocusState private var fieldFocused: Bool

    private func options(filter: String = "") -> [SpeakerNameOption] {
        SpeakerNameOptions.build(label: label, speakerNames: meeting.speakerNames,
                                 attendees: meeting.attendees, pastNames: pastNames, filter: filter)
    }

    /// "Sounds like X" from remembered voices — suggestion only, the click
    /// below is the confirmation (confirm-first rule).
    private var suggestion: (name: String, similarity: Float)? {
        guard rememberVoices, meeting.speakerNames[label] == nil,
              let embedding = meeting.speakerEmbeddings[label], !embedding.isEmpty
        else { return nil }
        return SpeakerProfileStore.match(embedding, in: modelContext,
                                         invited: meeting.attendees.map(\.displayName))
    }

    private func assign(_ finalName: String) {
        var names = meeting.speakerNames
        names[label] = finalName.nilIfEmpty
        meeting.speakerNames = names
        if rememberVoices, let finalName = finalName.nilIfEmpty,
           let embedding = meeting.speakerEmbeddings[label] {
            SpeakerProfileStore.remember(name: finalName, embedding: embedding, in: modelContext)
        }
        // A name another voice has = the same person split in two. Finished
        // meetings only: before that, speaker detection relabels the lines
        // and merges by name itself.
        if meeting.status == .done, meeting.mergeSameNamedSpeakers() { try? modelContext.save() }
        ExportFolder.refreshIfSaved(meeting)
        dismiss()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Who is this?")
                .font(Theme.Typography.caption)
                .fontWeight(.semibold)
            Text(playClip != nil
                 ? "Listen to a couple of moments from this voice."
                 : "You're hearing them live — type who it is.")
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Colors.ink2)

            if let suggestion {
                Button {
                    assign(suggestion.name)
                } label: {
                    Label("Sounds like \(suggestion.name) — confirm",
                          systemImage: "person.crop.circle.badge.checkmark")
                        .font(Theme.Typography.caption)
                        .fontWeight(.medium)
                }
                .tint(Theme.Colors.accent)
            }

            ForEach(playClip == nil ? [] : meeting.longestSegments(for: label), id: \.id) { clip in
                Button {
                    playClip?(clip.startTime, min(clip.endTime, clip.startTime + 8))
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                        Text("“\(String(clip.text.prefix(40)))…”")
                            .lineLimit(1)
                        Spacer()
                        Text("\(clip.formattedTimestamp) · \(Int(min(clip.endTime - clip.startTime, 8)))s")
                            .foregroundStyle(Theme.Colors.ink2)
                    }
                    .font(Theme.Typography.caption)
                }
                .buttonStyle(.plain)
                .padding(6)
                .background(Theme.Colors.chip.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            }

            TextField("Type or pick a name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($fieldFocused)
                .onSubmit {
                    assign(SpeakerNameOptions.resolve(name, among: options()))
                }

            nameList(options(filter: name == openedWith ? "" : name))

            Text("Renames every line from this voice. A single wrong line can be moved from the line’s right-click menu.")
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Colors.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Theme.Metrics.popoverPad)
        .frame(width: 300)
        .onAppear {
            name = meeting.speakerNames[label] ?? ""
            openedWith = name
            pastNames = SpeakerProfileStore.knownNames(in: modelContext, excluding: meeting.id)
            // Next tick: the popover's window isn't up yet on appear.
            DispatchQueue.main.async { fieldFocused = true }
        }
    }

    /// Everyone this voice could be, grouped. Scrolls once it gets long.
    @ViewBuilder
    private func nameList(_ shown: [SpeakerNameOption]) -> some View {
        if !shown.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(SpeakerNameOption.Group.allCases, id: \.self) { group in
                        let rows = shown.filter { $0.group == group }
                        if !rows.isEmpty {
                            Text(Self.title(group))
                                .font(Theme.Typography.sectionLabel)
                                .foregroundStyle(Theme.Colors.ink2)
                                .padding(.top, Theme.Metrics.tagInsetV)
                            if group == .thisCall {
                                Text("Same person? Pick their name to join the two.")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(Theme.Colors.ink3)
                            }
                            ForEach(rows, id: \.self) { nameRow($0) }
                        }
                    }
                }
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func nameRow(_ option: SpeakerNameOption) -> some View {
        Button { assign(option.name) } label: {
            VStack(alignment: .leading, spacing: 0) {
                Text(option.name)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Colors.ink)
                if option.showsEmail, let email = option.email {
                    Text(email)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(Theme.Colors.ink2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Metrics.tagInsetH)
            .padding(.vertical, Theme.Metrics.tagInsetV)
            .background(hovered == option ? Theme.Colors.selection : .clear,
                        in: RoundedRectangle(cornerRadius: Theme.Metrics.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? option : (hovered == option ? nil : hovered) }
        .help(option.group == .thisCall
              ? "Join this voice with \(option.name)’s lines"
              : "This voice is \(option.name)")
    }

    private static func title(_ group: SpeakerNameOption.Group) -> String {
        switch group {
        case .thisCall: "In this call"
        case .invite: "On the invite"
        case .past: "From past calls"
        }
    }
}

// MARK: - Transcript Segment Row

struct TranscriptSegmentRow: View {
    let segment: TranscriptSegment
    let isActive: Bool
    var themName: String? = nil
    /// Set for finished meetings: resolves per-speaker names and enables the
    /// naming chip + reassign menu. Nil keeps the row read-only (snapshots).
    var meeting: Meeting? = nil
    var playClip: ((TimeInterval, TimeInterval) -> Void)? = nil
    var onReassign: ((String) -> Void)? = nil
    /// Set when this line can anchor a truncate; the parent owns the confirm.
    var onTruncate: (() -> Void)? = nil
    /// Bottom of the transcript: nothing below it to cut.
    var isLastLine: Bool = false
    /// Set when this line can be bookmarked after the call.
    var onBookmark: (() -> Void)? = nil
    @State private var naming = false
    @State private var hovering = false

    /// Muted adaptive palette for the other side of the call — "Me" is always
    /// the accent, so these stay deliberately quiet.
    static let speakerColors: [Color] = [
        Color(lightHex: 0x6A8CAF, darkHex: 0x7FA4C6),
        Color(lightHex: 0x7A9A7A, darkHex: 0x93B593),
        Color(lightHex: 0x9A7AA0, darkHex: 0xB694BC)
    ]

    /// Resolved speaker name; the meeting's per-speaker names win, otherwise
    /// legacy themName behavior.
    private var displayLabel: String? {
        guard let label = segment.speakerLabel else { return nil }
        if let meeting { return meeting.displayName(forSpeaker: label) }
        if label == "Me" { return "Me" }
        return themName ?? label
    }

    private var isMe: Bool { segment.speakerLabel == "Me" }

    /// Whether the "this line is" reassign menu shows — the truncate item's
    /// divider only earns its place when there is something above it.
    private var canReassign: Bool { meeting != nil && onReassign != nil && !isMe }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            // Timestamp
            Text(segment.formattedTimestamp)
                .font(Theme.Typography.mono(11))
                .foregroundStyle(Theme.Colors.ink2)
                .frame(width: 40, alignment: .trailing)

            // Speaker chip — click to hear this voice and name it. The popover
            // anchors to this chip, right where the user clicked.
            if let speaker = displayLabel {
                if let meeting, let playClip, !isMe {
                    Button { naming = true } label: {
                        Text(speaker)
                            .font(Theme.Typography.caption)
                            .fontWeight(.medium)
                            .foregroundStyle(speakerColor(for: segment.speakerLabel ?? speaker))
                            .underline(segment.speakerLabel.map { meeting.speakerNames[$0] == nil } ?? false,
                                       pattern: .dot)
                            .frame(width: 70, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .help("Hear this voice and give it a name")
                    .popover(isPresented: $naming, arrowEdge: .bottom) {
                        if let label = segment.speakerLabel {
                            SpeakerNamePopover(meeting: meeting, label: label, playClip: playClip)
                        }
                    }
                } else {
                    Text(speaker)
                        .font(Theme.Typography.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(speakerColor(for: segment.speakerLabel ?? speaker))
                        .frame(width: 70, alignment: .leading)
                }
            }

            // Text
            Text(segment.text)
                .font(Theme.Typography.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            // The words are selectable, so right-click on them opens the
            // text menu, not ours: a hover button makes bookmarking findable.
            // Opacity (not if/else) keeps rows from jumping, and VoiceOver
            // and keyboard users still reach it.
            if let onBookmark {
                Button(action: onBookmark) {
                    Image(systemName: "bookmark")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(Theme.Colors.ink2)
                }
                .buttonStyle(.plain)
                .help("Bookmark this line")
                .accessibilityLabel("Bookmark this line")
                .opacity(hovering ? 1 : 0)
            }
        }
        .onHover { hovering = $0 }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(
            isActive ? Theme.Colors.accent.opacity(0.12) : Color.clear,
            in: RoundedRectangle(cornerRadius: Theme.Metrics.radius)
        )
        .animation(.easeInOut(duration: 0.15), value: isActive)
        .contextMenu {
            if let onBookmark {
                Button("Bookmark This Line") { onBookmark() }
                if canReassign || onTruncate != nil { Divider() }
            }

            // Fix a single misattributed line without touching the rest.
            if let meeting, let onReassign, !isMe {
                Menu("This line is") {
                    Button("Me") { onReassign("Me") }
                    // One entry per person: same-named voices are merged.
                    ForEach(meeting.otherSpeakerLabels, id: \.self) { label in
                        if label != segment.speakerLabel {
                            Button(meeting.displayName(forSpeaker: label)) { onReassign(label) }
                        }
                    }
                    // Detection can merge voices (#117): let the user add one.
                    Divider()
                    Button("New speaker…") {
                        onReassign(meeting.nextSpeakerLabel)
                        if playClip != nil { naming = true }
                    }
                }
            }

            // Leaving a recording running produces a tail of text Whisper
            // invents from near-silence. Cutting it is a transcript-only
            // edit — the audio file stays whole.
            if let onTruncate {
                if canReassign { Divider() }
                // Greyed rather than hidden on the last line. Hiding it left an
                // empty menu, and macOS draws nothing at all for one — a
                // right-click that silently does nothing reads as a broken app.
                Button("Delete Everything After This Line…", role: .destructive) {
                    onTruncate()
                }
                .disabled(isLastLine)
            }
        }
    }

    private func speakerColor(for label: String) -> Color {
        label == "Me"
            ? Theme.Colors.accent
            : Self.speakerColors[label.stableHash % Self.speakerColors.count]
    }
}

// MARK: - Stored Insight Row

struct StoredInsightRow: View {
    let insight: CallInsight
    /// Resolved visual style — caller supplies via KindResolver so the row is profile-aware.
    let kindStyle: KindStyle
    let onSeek: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: onSeek) {
                Text(insight.formattedCallTime)
                    .font(Theme.Typography.mono(11))
                    .underline()
                    .foregroundStyle(Theme.Colors.ink2)
            }
            .buttonStyle(.plain)
            .help("Play from this moment")

            Image(systemName: kindStyle.iconSystemName)
                .font(.appCaption)
                .foregroundStyle(kindStyle.color)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(insight.title)
                        .font(Theme.Typography.cardTitle)

                    if kindStyle.isPinned {
                        Label(
                            insight.isHandled ? "Handled" : "Unresolved",
                            systemImage: insight.isHandled ? "checkmark" : "exclamationmark.circle"
                        )
                        .font(.appCaption2)
                        .foregroundStyle(insight.isHandled ? Theme.Colors.good : Theme.Colors.warn)
                    }
                }

                Text(insight.detail)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(Theme.Colors.ink2)
                    .textSelection(.enabled)

                if let reply = insight.reply {
                    (Text("Try: ") + Text("“\(reply)”"))
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(Theme.Colors.action)
                        .textSelection(.enabled)
                }

                if let source = insight.source {
                    Label(source, systemImage: source == "general knowledge" ? "globe" : "doc.text")
                        .font(.appCaption2)
                        .foregroundStyle(Theme.Colors.ink3)
                }
            }
        }
    }
}

// MARK: - String Extension

extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }

    /// Deterministic non-negative hash. `hashValue` is per-process seeded, so
    /// hash-derived UI colors would reshuffle on every launch (and abs(Int.min)
    /// traps). Used for stable speaker/sidebar colors.
    var stableHash: Int {
        unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7FFF_FFFF }
    }

    /// "everyone agreed…" → "Everyone agreed…".
    var capitalizedFirst: String {
        prefix(1).uppercased() + dropFirst()
    }
}

// MARK: - Transcript items

/// A transcript row: a spoken line, or a bookmark between lines.
enum TranscriptItem: Identifiable {
    case segment(TranscriptSegment)
    case bookmark(Bookmark)

    var id: UUID {
        switch self {
        case .segment(let s): s.id
        case .bookmark(let b): b.id
        }
    }

    var time: TimeInterval {
        switch self {
        case .segment(let s): s.startTime
        case .bookmark(let b): b.time
        }
    }

    /// Lines in order, each bookmark placed just before the first line that
    /// starts after it (a mark at 12:34 sits between the 12:30 and 12:40
    /// lines). A bookmark at the same second as a line goes before it.
    static func merge(segments: [TranscriptSegment], bookmarks: [Bookmark]) -> [TranscriptItem] {
        var out: [TranscriptItem] = []
        var marks = bookmarks.sorted { $0.time < $1.time }[...]
        for segment in segments {
            while let next = marks.first, next.time <= segment.startTime {
                out.append(.bookmark(next))
                marks = marks.dropFirst()
            }
            out.append(.segment(segment))
        }
        out.append(contentsOf: marks.map { .bookmark($0) })
        return out
    }
}
