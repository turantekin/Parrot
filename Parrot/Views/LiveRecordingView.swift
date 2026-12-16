import SwiftUI
import AppKit
import SwiftData

/// Which pane the live side panel shows.
enum LiveSideTab: String {
    case transcript
    case notes
}

/// Live screen v2 — the copilot is the center stage (it's what the user follows
/// mid-call); the transcript lives on the right as a collapsible chat-bubble
/// panel that also hosts per-call Notes.
struct LiveRecordingView: View {
    @Environment(RecordingManager.self) private var recordingManager
    @State private var autoScroll = true
    @State private var showCopilot = true
    @State private var copilotJumpTarget: TimeInterval?
    /// Time-sorted segments for the live list, recomputed only when a new segment
    /// is committed (the count changes) — not on every interim transcript tick —
    /// so the streaming live text doesn't re-sort the whole transcript several
    /// times a second.
    @State private var displayedSegments: [TranscriptSegment] = []
    @AppStorage("copilotEnabled") private var copilotEnabled = false
    @AppStorage("liveSideTab") private var sideTabRaw = LiveSideTab.transcript.rawValue
    @AppStorage("liveSideCollapsed") private var sideCollapsed = false
    /// The mark just made from the Mark button — drives the label popover.
    @State private var labelingMark: Bookmark?
    @State private var markLabel = ""
    /// "Marked 12:34" confirmation, whichever path marked (button, menu,
    /// the ⌃⌥M hotkey from another app).
    @State private var markFlash: String?

    private var sideTab: LiveSideTab { LiveSideTab(rawValue: sideTabRaw) ?? .transcript }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            recordingHeader

            Divider()

            // Audio waveform
            AudioWaveformView(level: recordingManager.audioCaptureManager.audioLevel)
                .frame(height: 40)
                .padding(.horizontal, Theme.Metrics.pad)

            deviceBar

            Divider()

            if let heard = recordingManager.transcriptionEngine.languageMismatch {
                LanguageMismatchBanner(
                    heard: heard,
                    current: TranscriptionLanguage.selected,
                    onSwitch: { recordingManager.transcriptionEngine.switchLanguage(to: heard) },
                    onKeep: { recordingManager.transcriptionEngine.dismissLanguageMismatch() })
                Divider()
            }

            // Copilot center stage + collapsible side panel. Drag the divider to
            // resize; without the copilot the side panel takes the whole stage.
            HSplitView {
                if copilotEnabled && showCopilot {
                    CopilotPanelView(transcriptJumpTarget: $copilotJumpTarget)

                    if sideCollapsed {
                        collapsedRail
                    } else {
                        sidePanelBody
                            .frame(minWidth: 300, idealWidth: 380, maxWidth: 560)
                    }
                } else {
                    sidePanelBody
                        .frame(minWidth: 380, maxWidth: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Recording Header

    private var recordingHeader: some View {
        HStack {
            // Recording indicator
            HStack(spacing: 8) {
                Circle()
                    .fill(Theme.Colors.stop)
                    .frame(width: 10, height: 10)

                Text("Recording")
                    .font(.appHeadline)
                    .foregroundStyle(Theme.Colors.stop)
            }

            Spacer()

            // Timer
            Text(recordingManager.formattedElapsedTime)
                .font(Theme.Typography.mono(15, .medium))

            Spacer()

            consentButton
                .padding(.trailing, Theme.Metrics.controlGap)

            if UserDefaults.standard.bool(forKey: ScreenRecorder.enabledKey) {
                screenButton
                    .padding(.trailing, Theme.Metrics.controlGap)
            }

            muteButton
                .padding(.trailing, Theme.Metrics.controlGap)

            markButton
                .padding(.trailing, Theme.Metrics.controlGap)

            assistantSwitch

            // Copilot panel toggle
            if copilotEnabled {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showCopilot.toggle()
                    }
                } label: {
                    Image(systemName: "sparkles")
                        .font(.appHeadline)
                        .foregroundStyle(showCopilot ? Theme.Colors.accent : Theme.Colors.ink2)
                }
                .buttonStyle(.plain)
                .help(showCopilot ? "Hide the Assistant" : "Show the Assistant")
                .padding(.trailing, 12)
            }

            // Stop button. Stop drains the transcription backlog (can take a few
            // seconds on a long call), so show that instead of looking hung.
            Button {
                Task {
                    await recordingManager.stopRecording()
                }
            } label: {
                Label(recordingManager.isStopping ? "Finalizing…" : "Stop",
                      systemImage: "stop.circle.fill")
                    .font(.appHeadline)
                    .foregroundStyle(recordingManager.isStopping ? Theme.Colors.ink2 : Theme.Colors.stop)
            }
            .buttonStyle(.plain)
            .disabled(recordingManager.isStopping)
        }
        .padding(.horizontal, Theme.Metrics.pad)
        .padding(.vertical, 12)
    }

    // MARK: - Consent

    @AppStorage(Consent.remindKey) private var remindConsent = true

    private var consent: Consent? { recordingManager.currentMeeting?.consent }

    /// Copies the recording notice for the call chat, or notes a spoken
    /// OK. Orange until used when the reminder is on.
    private var consentButton: some View {
        Menu {
            Button("Copy Recording Notice for the Chat") {
                recordingManager.recordConsent(.noticeShared)
            }
            Button("Everyone Agreed Out Loud") {
                recordingManager.recordConsent(.verbal)
            }
            Divider()
            Text(Consent.currentNotice)
        } label: {
            Label(consent == nil ? "Consent" : "Consent noted",
                  systemImage: consent == nil ? "person.wave.2" : "checkmark.shield")
                .font(.appHeadline)
                .foregroundStyle(consent == nil && remindConsent ? Theme.Colors.warn : Theme.Colors.ink2)
        }
        // Not .borderlessButton: that style repaints the label in the
        // control color, and the orange reminder never showed.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(consent?.summary.capitalizedFirst ?? "Tell everyone the call is recorded, and keep a record of it")
    }

    // MARK: - Assistant on/off

    /// Recorder only, no AI spend: off stops every Assistant call mid-call.
    /// Shown even with the panel hidden; the report is still written at the end.
    @ViewBuilder private var assistantSwitch: some View {
        let engine = recordingManager.callAnalysisEngine
        if engine.isSetUp {
            Toggle("Assistant", isOn: Binding(get: { !engine.isPaused }, set: { engine.setPaused(!$0) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.appHeadline)
                // Dimmed when off: behind the call app the switch itself greys out either way.
                .foregroundStyle(engine.isPaused ? Theme.Colors.ink3 : Theme.Colors.ink)
                .fixedSize()
                .help(engine.isPaused
                    ? "Turn the Assistant on"
                    : "Turn the Assistant off. Recording and transcript keep going, and nothing more is spent.")
                .padding(.trailing, Theme.Metrics.controlGap)
        }
    }

    // MARK: - Record screen

    /// Shows whether the screen is being recorded, and starts, pauses or
    /// resumes it. Pressing it overrides the camera rule for this call.
    private var recordsWholeScreen: Bool {
        UserDefaults.standard.string(forKey: ScreenRecorder.scopeKey) == ScreenRecorder.Scope.display.rawValue
    }

    private var screenButton: some View {
        let state = recordingManager.screenState
        let look: (title: String, icon: String, color: Color) = switch state {
        case .off where recordingManager.screenError != nil: ("Screen not recorded", "exclamationmark.triangle", Theme.Colors.warn)
        case .off, .waitingForCamera: ("Record screen", "rectangle.dashed.badge.record", Theme.Colors.ink2)
        case .waitingForWindow: ("No call window", "rectangle.dashed", Theme.Colors.warn)
        case .recording: ("Screen", "record.circle", Theme.Colors.stop)
        case .paused: ("Screen paused", "pause.circle", Theme.Colors.warn)
        }
        let help: String = switch state {
        case .off: "Record the screen from now on, in step with the audio."
        case .waitingForCamera: "Starts by itself when your camera turns on. Click to start now."
        case .waitingForWindow: "Nothing is being recorded. Parrot starts as soon as it finds the call window. Click to stop looking. To record everything, choose The whole screen in Settings → Recording."
        case .recording: "Recording \(recordsWholeScreen ? "the whole screen" : "the call window"). Click to pause; nothing is captured while paused."
        case .paused: "Paused: nothing is being captured. Click to resume."
        }
        return Button {
            Task { await recordingManager.toggleScreenRecording() }
        } label: {
            Label(look.title, systemImage: look.icon)
                .font(.appHeadline)
                .foregroundStyle(look.color)
        }
        .buttonStyle(.plain)
        .disabled(recordingManager.isStopping || recordingManager.screenBusy)
        .help(recordingManager.screenError.map { "\(help)\n\nLast try failed: \($0)" } ?? help)
    }

    // MARK: - Mute me

    /// Parrot's own mute (#96): it opens the mic itself, so muting in Zoom or
    /// Teams never reaches it.
    private var muteButton: some View {
        Button {
            recordingManager.toggleMute()
        } label: {
            Label(recordingManager.isMuted ? "Unmute me" : "Mute me",
                  systemImage: recordingManager.isMuted ? "mic.slash.fill" : "mic.fill")
                .font(.appHeadline)
                .foregroundStyle(recordingManager.isMuted ? Theme.Colors.warn : Theme.Colors.accent)
        }
        .buttonStyle(.plain)
        .disabled(recordingManager.isStopping)
        .help("Stop recording your side until you unmute. Muting in Zoom or Teams doesn't reach Parrot. \(GlobalHotKey.Combo.muteMe.display) works from any app.")
    }

    // MARK: - Mark moment

    private var markCount: Int { recordingManager.currentMeeting?.bookmarks.count ?? 0 }

    private var markButton: some View {
        HStack(spacing: 6) {
            if let markFlash {
                Text(markFlash)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.Colors.accent)
                    .transition(.opacity)
            }
            Button {
                if let mark = recordingManager.markMoment() {
                    markLabel = ""
                    labelingMark = mark
                }
            } label: {
                Label(markCount > 0 ? "Mark (\(markCount))" : "Mark",
                      systemImage: markCount > 0 ? "bookmark.fill" : "bookmark")
                    .font(.appHeadline)
                    .foregroundStyle(Theme.Colors.accent)
            }
            .buttonStyle(.plain)
            .disabled(recordingManager.isStopping)
            .help("Mark this moment for the report (\(GlobalHotKey.Combo.markMoment.display) works from any app)")
            .popover(item: $labelingMark, arrowEdge: .bottom) { mark in
                markLabelPopover(mark)
            }
        }
        .onChange(of: recordingManager.lastMarked) { _, mark in
            guard let mark else { return }
            withAnimation { markFlash = "Marked \(Receipts.stamp(mark.time))" }
            Task {
                try? await Task.sleep(for: .seconds(2))
                withAnimation { if markFlash == "Marked \(Receipts.stamp(mark.time))" { markFlash = nil } }
            }
        }
    }

    /// Optional label for a fresh mark. Return saves; clicking away keeps
    /// whatever was typed (the mark itself already exists).
    private func markLabelPopover(_ mark: Bookmark) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Marked \(Receipts.stamp(mark.time))")
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Colors.ink)
            TextField("What's happening here? (optional)", text: $markLabel)
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
                .onSubmit { labelingMark = nil }
        }
        .padding(Theme.Metrics.popoverPad)
        .onDisappear {
            let label = markLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty { recordingManager.labelMoment(mark.id, label: label) }
        }
    }

    // MARK: - Device Bar

    /// Shows which input/output devices are in use and a live mic level, so the
    /// user can see whether their own voice is actually being picked up.
    private var deviceBar: some View {
        let cap = recordingManager.audioCaptureManager
        return HStack(spacing: 12) {
            Image(systemName: cap.micActive && !cap.micMuted ? "mic.fill" : "mic.slash.fill")
                .foregroundStyle(cap.micActive && !cap.micMuted ? Theme.Colors.good : Theme.Colors.warn)
            Text(cap.inputDeviceName.isEmpty ? "No input" : cap.inputDeviceName)
                .font(.appCaption)
                .lineLimit(1)
            MicLevelView(level: cap.micLevel)
            if cap.micMuted {
                Label("muted — Parrot isn't recording you", systemImage: "mic.slash.circle.fill")
                    .font(.appCaption2)
                    .foregroundStyle(Theme.Colors.warn)
            }
            if !cap.micActive || cap.micSeemsDead {
                Button {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                } label: {
                    Label("not hearing you — enable mic", systemImage: "exclamationmark.triangle.fill")
                        .font(.appCaption2)
                        .foregroundStyle(Theme.Colors.warn)
                }
                .buttonStyle(.plain)
                .help("Open Microphone privacy settings and enable Parrot")
            }

            if cap.micVeryQuiet {
                Button {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!)
                } label: {
                    Label("mic is very quiet — raise input volume", systemImage: "mic.and.signal.meter")
                        .font(.appCaption2)
                        .foregroundStyle(Theme.Colors.warn)
                }
                .buttonStyle(.plain)
                .help("Your voice reaches Parrot far below normal speech level — usually a low input volume in System Settings → Sound. Transcription still works, but accuracy improves with more signal.")
            }

            if cap.micSignalLost {
                Label("mic muted by another app — reclaiming", systemImage: "mic.slash.circle.fill")
                    .font(.appCaption2)
                    .foregroundStyle(Theme.Colors.warn)
                    .help("macOS is delivering pure silence from the microphone — usually a call app (browser meeting, Zoom) holding it. Parrot retries automatically and recovers the moment the mic frees up. Everyone else's audio keeps recording meanwhile.")
            }

            if cap.echoCancellerStarved {
                Label("echo cancel inactive", systemImage: "waveform.slash")
                    .font(.appCaption2)
                    .foregroundStyle(Theme.Colors.warn)
                    .help("System audio isn't in the expected format, so speaker bleed may transcribe as \"Me\". Headphones avoid this entirely.")
            }

            if recordingManager.transcriptionEngine.micHearsSpeakers {
                Label("headphones recommended", systemImage: "headphones")
                    .font(.appCaption2)
                    .foregroundStyle(Theme.Colors.warn)
                    .help("Your mic is hearing the other side through the speakers. Parrot filters most of it out, but headphones give a cleaner transcript.")
            }

            if let notice = recordingManager.transcriptionEngine.cloudNotice {
                Label(notice, systemImage: "icloud.slash")
                    .font(.appCaption2)
                    .foregroundStyle(Theme.Colors.warn)
            }

            Spacer()

            Image(systemName: "speaker.wave.2.fill")
                .foregroundStyle(Theme.Colors.ink2)
            Text(cap.outputDeviceName.isEmpty ? "Output" : cap.outputDeviceName)
                .font(.appCaption)
                .foregroundStyle(Theme.Colors.ink2)
                .lineLimit(1)
        }
        .padding(.horizontal, Theme.Metrics.pad)
        .padding(.vertical, 4)
    }

    // MARK: - Side panel (Transcript | Notes)

    private var sidePanelBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: Binding(
                    get: { sideTab },
                    set: { sideTabRaw = $0.rawValue }
                )) {
                    Text("Transcript").tag(LiveSideTab.transcript)
                    Text("Notes").tag(LiveSideTab.notes)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { sideCollapsed = true }
                } label: {
                    Image(systemName: "sidebar.right")
                        .foregroundStyle(Theme.Colors.ink2)
                }
                .buttonStyle(.plain)
                .help("Collapse this panel")
            }
            .padding(8)

            Divider()

            switch sideTab {
            case .transcript: transcriptArea
            case .notes: notesArea
            }
        }
        .background(Theme.Colors.panel)
    }

    /// Slim rail shown when the side panel is collapsed — one click reopens
    /// straight to the wanted tab.
    private var collapsedRail: some View {
        VStack(spacing: 16) {
            Button {
                sideTabRaw = LiveSideTab.transcript.rawValue
                withAnimation(.easeInOut(duration: 0.2)) { sideCollapsed = false }
            } label: {
                Image(systemName: "text.bubble")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.Colors.ink2)
            }
            .buttonStyle(.plain)
            .help("Show transcript")

            Button {
                sideTabRaw = LiveSideTab.notes.rawValue
                withAnimation(.easeInOut(duration: 0.2)) { sideCollapsed = false }
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.Colors.ink2)
            }
            .buttonStyle(.plain)
            .help("Show notes")

            Spacer()
        }
        .padding(.top, 12)
        .frame(width: 44)
        .frame(maxHeight: .infinity)
        .background(Theme.Colors.panel)
    }

    // MARK: - Notes (live)

    @ViewBuilder
    private var notesArea: some View {
        if let meeting = recordingManager.currentMeeting {
            @Bindable var meeting = meeting
            ZStack(alignment: .topLeading) {
                TextEditor(text: $meeting.notes)
                    .font(Theme.Typography.body)
                    .scrollContentBackground(.hidden)
                    .padding(12)

                if meeting.notes.isEmpty {
                    Text("Type notes — saved with this call.")
                        .font(Theme.Typography.body)
                        .foregroundStyle(Theme.Colors.ink3)
                        .padding(.top, 20)
                        .padding(.leading, 16)
                        .allowsHitTesting(false)
                }
            }
        } else {
            Spacer()
        }
    }

    // MARK: - Transcript (chat bubbles)

    private var transcriptArea: some View {
        GeometryReader { viewport in
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(displayedSegments.enumerated()), id: \.element.id) { index, segment in
                            ChatBubbleRow(
                                segment: segment,
                                isFirstOfGroup: index == 0
                                    || displayedSegments[index - 1].speakerLabel != segment.speakerLabel,
                                speakerSuggestions: recordingManager.liveSpeakerSuggestions,
                                meeting: recordingManager.currentMeeting
                            )
                            .id(segment.id)
                        }

                        // The Granola-style "typing" bubble: shows while speech is
                        // landing — pulsing dots as soon as someone talks, interim
                        // text when the backend streams it (chunked backends like
                        // Groq have no interims, so dots carry the liveness).
                        if !recordingManager.transcriptionEngine.currentText.isEmpty
                            || recordingManager.transcriptionEngine.isHearingSpeech {
                            TypingBubble(text: recordingManager.transcriptionEngine.currentText,
                                         speaker: recordingManager.transcriptionEngine.currentSpeaker)
                                .id("currentText")
                                .padding(.top, 8)
                        }

                        if recordingManager.currentMeeting?.segments.isEmpty == true
                            && recordingManager.transcriptionEngine.currentText.isEmpty
                            && !recordingManager.transcriptionEngine.isHearingSpeech {
                            Text("Parrot is listening...")
                                .font(Theme.Typography.body)
                                .foregroundStyle(Theme.Colors.ink3)
                                .italic()
                                .padding(.horizontal)
                                .padding(.top, 20)
                        }

                        // Live-edge sentinel: a stable scroll anchor that also
                        // measures how far below the fold the bottom is, so a
                        // manual scroll-up pauses auto-scroll instead of the view
                        // yanking back down mid-read (CopilotPanelView pattern).
                        Color.clear
                            .frame(height: 1)
                            .id("liveEdge")
                            .background(
                                GeometryReader { geo in
                                    Color.clear.preference(
                                        key: BottomDistancePreferenceKey.self,
                                        value: geo.frame(in: .named("liveTranscript")).minY
                                            - viewport.size.height
                                    )
                                }
                            )
                    }
                    .padding(12)
                }
                // Native chat-style behavior: content stays pinned to the live
                // edge while the user is at the bottom, and holds position when
                // they scroll up. Replaces the per-segment scrollTo, which
                // fought the user's own scrolling (and broke entirely when the
                // window was resized — "can't reach the latest lines").
                .defaultScrollAnchor(.bottom)
                .coordinateSpace(name: "liveTranscript")
                .onPreferenceChange(BottomDistancePreferenceKey.self) { distance in
                    // Drives only the "Resume live" pill now (with hysteresis so
                    // a freshly appended row doesn't flicker it).
                    if distance > 150 {
                        autoScroll = false
                    } else if distance < 60 {
                        autoScroll = true
                    }
                }

                // After jumping to a past moment, offer a way back to the live edge.
                if !autoScroll {
                    Button {
                        autoScroll = true
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo("liveEdge", anchor: .bottom)
                        }
                    } label: {
                        Label("Resume live", systemImage: "arrow.down.to.line")
                            .font(Theme.Typography.caption.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.Colors.line))
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .onChange(of: recordingManager.currentMeeting?.segments.count) {
                // A new segment was committed — refresh the cached sorted list
                // (the only place the sort runs now). Scrolling is handled by
                // defaultScrollAnchor(.bottom); no programmatic scroll here.
                displayedSegments = recordingManager.currentMeeting?.sortedSegments ?? []
            }
            .task(id: recordingManager.currentMeeting?.id) {
                // Seed on appear and reseed if the meeting changes (e.g. navigating
                // back into a live recording).
                displayedSegments = recordingManager.currentMeeting?.sortedSegments ?? []
            }
            .onChange(of: copilotJumpTarget) { _, target in
                guard let target,
                      let meeting = recordingManager.currentMeeting else { return }
                // Jumping to the transcript implies wanting to SEE it.
                sideTabRaw = LiveSideTab.transcript.rawValue
                sideCollapsed = false
                // Nearest segment at or before the insight's moment.
                let segment = meeting.sortedSegments.last { $0.startTime <= target }
                    ?? meeting.sortedSegments.first
                if let segment {
                    autoScroll = false
                    withAnimation(.easeOut(duration: 0.25)) {
                        proxy.scrollTo(segment.id, anchor: .center)
                    }
                }
                copilotJumpTarget = nil
            }
        }
        }
    }
}

/// Distance (pt) between the transcript's live edge and the bottom of the
/// visible viewport. 0-ish = pinned to live.
private struct BottomDistancePreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - Chat Bubble Row

/// One transcript segment as an iMessage-style bubble: Them on the left in
/// chip gray, Me on the right in the accent tint. Consecutive same-speaker
/// bubbles group; the label + timestamp show only on the first of a group.
struct ChatBubbleRow: View {
    let segment: TranscriptSegment
    let isFirstOfGroup: Bool
    /// Live voiceprint suggestions (label → known name) from the sweep. The
    /// "?" suffix keeps it a suggestion — the stored label stays neutral until
    /// the user confirms (tap the label, or the post-call naming flow).
    var speakerSuggestions: [String: String] = [:]
    /// Set during live recording: makes non-Me labels tappable to name the
    /// voice mid-call (popover without clips — the voice is audibly live).
    var meeting: Meeting? = nil
    @State private var naming = false

    private var isMe: Bool { segment.speakerLabel == "Me" }

    private var displayLabel: String {
        guard let label = segment.speakerLabel else { return "Speaker" }
        if let assigned = meeting?.speakerNames[label] { return assigned }
        if let known = speakerSuggestions[label] { return "\(known)?" }
        return label
    }

    var body: some View {
        VStack(alignment: isMe ? .trailing : .leading, spacing: 3) {
            if isFirstOfGroup {
                HStack(spacing: 6) {
                    if let meeting, let label = segment.speakerLabel, !isMe,
                       label != AudioSource.them.label {
                        Button { naming = true } label: {
                            Text(displayLabel)
                                .font(.appCaption.weight(.medium))
                                .foregroundStyle(Theme.Colors.ink2)
                                .underline(meeting.speakerNames[label] == nil, pattern: .dot)
                        }
                        .buttonStyle(.plain)
                        .help("Name this voice")
                        .popover(isPresented: $naming, arrowEdge: .bottom) {
                            SpeakerNamePopover(meeting: meeting, label: label)
                        }
                    } else {
                        Text(displayLabel)
                            .font(.appCaption.weight(.medium))
                            .foregroundStyle(isMe ? Theme.Colors.accent : Theme.Colors.ink2)
                    }
                    Text(segment.formattedTimestamp)
                        .font(Theme.Typography.mono(11))
                        .foregroundStyle(Theme.Colors.ink3)
                }
                .padding(.top, 8)
                .padding(isMe ? .trailing : .leading, 6)
            }

            Text(segment.text)
                .font(Theme.Typography.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    isMe ? Theme.Colors.accent.opacity(0.12) : Theme.Colors.chip,
                    in: RoundedRectangle(cornerRadius: Theme.Metrics.radius)
                )
        }
        .frame(maxWidth: .infinity, alignment: isMe ? .trailing : .leading)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}

// MARK: - Typing Bubble

/// The in-progress transcription: interim text in a soft bubble with three
/// pulsing dots — speech is landing right now. Hangs under whichever speaker
/// the preview came from (Me right in a faint accent wash, Them left in
/// dimmed chip gray — the committed bubbles' sides, at lower opacity), and is
/// replaced by the real bubble when the segment commits.
struct TypingBubble: View {
    let text: String
    var speaker: AudioSource?

    private var isMe: Bool { speaker == .me }

    var body: some View {
        HStack(alignment: .bottom, spacing: 7) {
            if !text.isEmpty {
                Text(text)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Colors.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TypingDots()
                .padding(.bottom, 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            isMe ? Theme.Colors.accent.opacity(0.07) : Theme.Colors.chip.opacity(0.7),
            in: RoundedRectangle(cornerRadius: Theme.Metrics.radius)
        )
        .frame(maxWidth: .infinity, alignment: isMe ? .trailing : .leading)
    }
}

/// Three dots pulsing in a staggered wave.
struct TypingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { i in
                    Circle()
                        .fill(Theme.Colors.ink3)
                        .frame(width: 5, height: 5)
                        .opacity(0.3 + 0.7 * (sin(t * 4.2 - Double(i) * 0.9) + 1) / 2)
                }
            }
        }
    }
}

// MARK: - Mic Level Meter

struct MicLevelView: View {
    let level: Float
    private let bars = 10

    var body: some View {
        let active = Int(min(max(level * 25, 0), 1) * Float(bars))
        return HStack(spacing: 2) {
            ForEach(0..<bars, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i < active ? Theme.Colors.accent : Theme.Colors.chip)
                    .frame(width: 3, height: 12)
            }
        }
        .animation(.linear(duration: 0.08), value: level)
    }
}

// MARK: - Audio Waveform

struct AudioWaveformView: View {
    let level: Float
    @State private var levels: [Float] = Array(repeating: 0, count: 50)

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<levels.count, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1)
                    .fill(Theme.Colors.accent.opacity(0.6))
                    .frame(width: 3, height: max(2, CGFloat(levels[index]) * 60))
            }
        }
        .frame(maxWidth: .infinity)
        .onChange(of: level) { _, newValue in
            levels.removeFirst()
            levels.append(newValue)
        }
        .animation(.linear(duration: 0.1), value: levels)
    }
}

/// The wrong-language banner: across the call screen, with real buttons,
/// so it can't be mistaken for a status label. A pinned English on a
/// Turkish call turns every line into nonsense until it's switched.
struct LanguageMismatchBanner: View {
    let heard: String
    /// The language the call is set to (nil = auto-detect).
    let current: String?
    var onSwitch: () -> Void = {}
    var onKeep: () -> Void = {}

    var body: some View {
        let name = TranscriptionLanguage.name(heard)
        let currentName = current.map(TranscriptionLanguage.name)
        HStack(spacing: Theme.Metrics.controlGap) {
            Image(systemName: "character.bubble")
                .font(.appTitle3)
                .foregroundStyle(Theme.Colors.warn)
            VStack(alignment: .leading, spacing: 2) {
                Text(currentName.map { "This call sounds like \(name), but Parrot is set to \($0)." }
                     ?? "This call sounds like \(name).")
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Colors.ink)
                Text("Lines come out wrong until you switch. Your next calls use it too.")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(Theme.Colors.ink2)
            }
            Spacer(minLength: Theme.Metrics.controlGap)
            if let currentName {
                Button("Keep \(currentName)", action: onKeep)
            }
            // No Return shortcut: typing notes mid-call must never switch it.
            Button("Switch to \(name)", action: onSwitch)
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, Theme.Metrics.pad)
        .padding(.vertical, Theme.Metrics.bannerInsetV)
        .background(Theme.Colors.alertFill)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.Colors.alertLine).frame(height: 1) }
    }
}
